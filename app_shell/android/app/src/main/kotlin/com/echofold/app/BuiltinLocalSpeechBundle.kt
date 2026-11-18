package com.echofold.app

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import com.echofold.asr.engine.LocalSpeechRuntime
import com.echofold.asr.engine.LocalSpeechSegment
import com.echofold.asr.install.InstallationIds
import com.echofold.asr.install.JdkHttpRangeClient
import com.echofold.asr.install.ModelInstaller
import com.echofold.asr.model.ModelChannel
import com.echofold.asr.model.ModelManifest
import com.echofold.asr.repository.FileLeaseStore
import com.echofold.asr.repository.FileModelIndexStore
import com.echofold.asr.repository.ModelLeaseManager
import com.echofold.asr.repository.ModelRepository
import com.echofold.asr.trust.ManifestVerifier
import com.echofold.asr.trust.TrustedKeyRegistry
import com.echofold.asr.internal.sha256Hex
import com.echofold.capture.pcm.SessionAsrBinding
import com.echofold.capture.pcm.SessionAsrFactory
import com.echofold.capture.pcm.SessionAsrSink
import com.echofold.core.asr.ContinuousPcmResampler
import com.echofold.core.asr.engine.*
import java.io.File
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** 固定 SenseVoiceSmall INT8、Silero VAD 与 ERes2Net 本地模型包。 */
internal class BuiltinLocalSpeechBundle private constructor(private val context: Context) : java.io.Closeable {
    private val root = File(context.filesDir, "asr")
    private val indexStore = FileModelIndexStore(File(root, "echofold-model-index.json"))
    val repository = ModelRepository(
        indexStore,
        ModelLeaseManager(FileLeaseStore(File(root, "echofold-model-leases.json"))),
    )
    private val installer = ModelInstaller(root, JdkHttpRangeClient(), android.os.Build.SUPPORTED_ABIS.first(), RUNTIME_VERSION)
    private val verifier = ManifestVerifier(TrustedKeyRegistry.empty(),
        com.echofold.asr.trust.FileAcceptedGenerationStore(File(root, "accepted-generations.json")))

    private var runtime: LocalSpeechRuntime? = null
    private var runtimeInstallationId: String? = null
    private var runtimeLeaseId: String? = null
    private var activeSessions = 0
    private var clients = 0
    private var closed = false
    private var rebuildReason = "initial"
    private var runtimeGeneration = 0
    private val recoveredLeases = java.util.concurrent.atomic.AtomicBoolean(false)
    private val warmup = ModelWarmupState()
    private val lifecycle = ModelLifecycle(
        repository, indexStore, warmup, MODEL_ID, MODEL_VERSION,
        { ModelLifecycle.RuntimeView(runtimeInstallationId, runtimeGeneration, rebuildReason) },
        { activeSessions },
        { reason -> invalidateEngine(reason) },
        { warmupAsync() },
    )
    private val warmupExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { task ->
        Thread(task, "echofold-model-warmup").apply { isDaemon = true }
    }

    fun status(): Map<String, Any?> {
        val selected = repository.current()?.takeIf { it.modelId == MODEL_ID && it.modelVersion == MODEL_VERSION }
        return mapOf(
            "available" to (selected != null),
            "selectedInstallationId" to selected?.installationId,
            "modelId" to selected?.manifest?.modelId,
            "version" to selected?.manifest?.version,
            "source" to selected?.source?.name,
            "models" to repository.list().map { model -> lifecycle.modelEntry(model, selected) },
            "runtimeVersion" to RUNTIME_VERSION,
            "warmState" to (warmup.toStatusMap() + ("rebuildReason" to rebuildReason) + ("generation" to runtimeGeneration)),
            "license" to LICENSE,
            "licenseUrls" to LICENSE_URLS,
            "bundleFiles" to FILES.keys.toList(),
            "bundleManifest" to FILES.map { (name, file) -> mapOf("file" to name, "size" to file.size, "sha256" to file.sha256) },
            "modelSources" to SOURCES,
            "message" to if (selected == null) "请导入 SenseVoiceSmall INT8 + Silero VAD + ERes2Net 新模型包；旧 X-ASR 文件保留，但不用于本路线。仍可仅录音。" else "SenseVoiceSmall INT8 本地模型包已安装；分人效果须真机验收。",
        ) + lifecycle.readiness(selected)
    }

    /** 删除安装：选中/租用中先 pending-delete，零引用后物理清理。 */
    @Synchronized
    fun deleteInstallation(installationId: String): Map<String, Any?> = lifecycle.delete(installationId)

    /** 回滚到上一个兼容安装并预热；活动会话期间拒绝。 */
    @Synchronized
    fun rollback(installationId: String?): com.echofold.asr.repository.InstalledModel = lifecycle.rollback(installationId)

    /** 重建运行时并重新预热当前选择；失败原因可经 status() 查询。 */
    @Synchronized
    fun retryWarmup(): Map<String, Any?> = lifecycle.retryWarmup()

    fun resolveModel(installationId: String): ModelRef {
        val selected = repository.find(installationId) ?: throw AsrEngineException("固定模型安装不存在")
        require(selected.modelId == MODEL_ID && selected.modelVersion == MODEL_VERSION) { "旧模型不能用于 SenseVoice 路线，请导入新模型包" }
        return ModelRef(selected.modelId, selected.modelVersion, selected.installationId, selected.sha256)
    }

    @Synchronized
    private fun ensureRuntime(model: ModelRef): LocalSpeechRuntime {
        check(!closed) { "模型管理器已关闭" }
        if (runtimeInstallationId == model.installationId) return checkNotNull(runtime)
        check(activeSessions == 0) { "模型正在使用，不能切换" }
        closeRuntime()
        val selected = repository.find(model.installationId) ?: throw AsrEngineException("固定模型安装不存在")
        check(resolveModel(model.installationId) == model) { "固定模型身份不符" }
        val lease = repository.acquireLease(model.installationId, "local-speech-runtime")
        try {
            val created = LocalSpeechRuntime(File(selected.directoryPath), threads = 2)
            runtime = created
            runtimeInstallationId = model.installationId
            runtimeLeaseId = lease.leaseId
            runtimeGeneration++
            return created
        } catch (error: Throwable) {
            repository.releaseLease(lease.leaseId)
            throw error
        }
    }

    fun acquireEngine(sessionId: String, model: ModelRef, onText: (LocalSpeechSegment) -> Unit): AsrEngine =
        acquireEngine(sessionId, model, onText, { }, { })

    @Synchronized
    private fun acquireEngine(sessionId: String, model: ModelRef, onText: (LocalSpeechSegment) -> Unit,
        onSpeaker: (com.echofold.asr.engine.LocalSpeakerSpan) -> Unit, onSpeakerFailure: (String) -> Unit): AsrEngine {
        check(activeSessions == 0) { "模型正在录音或重识别，请稍后再试" }
        val shared = ensureRuntime(model)
        val lease = repository.acquireLease(model.installationId, sessionId)
        val delegate = try { shared.newSession(sessionId, onText, onSpeaker, onSpeakerFailure) }
        catch (error: Throwable) { repository.releaseLease(lease.leaseId); throw error }
        activeSessions++
        return object : AsrEngine {
            private var released = false
            override fun initialize(config: AsrConfig) = delegate.initialize(config)
            override fun acceptPcm(frame: PcmFrame) = delegate.acceptPcm(frame)
            override fun flushSegment() = delegate.flushSegment()
            override fun discardPendingAudio() = delegate.discardPendingAudio()
            override fun close() {
                synchronized(this) { if (released) return; released = true }
                try { delegate.close() } finally {
                    synchronized(this@BuiltinLocalSpeechBundle) {
                        repository.releaseLease(lease.leaseId)
                        activeSessions--
                        if (closed || clients == 0) closeRuntime()
                    }
                }
            }
        }
    }

    val sessionFactory = SessionAsrFactory { sessionId, onFinal, onSpeaker, onSpeakerFailure, onOverload, onFailure ->
        val model = resolveModel(repository.current()?.installationId ?: throw AsrEngineException("尚未选择新模型包"))
        val config = AsrConfig(model)
        val session = acquireEngine(sessionId, model,
            { onFinal(it.text, it.capturedStartMs, it.capturedEndMs, it.captureStartedMonoNs, it.captureEndedMonoNs) },
            { onSpeaker(it.capturedStartMs, it.capturedEndMs, it.speakerId, it.status, it.revision, it.confidence) }, onSpeakerFailure)
        val resampler = ContinuousPcmResampler()
        val tracked = object : AsrEngine {
            override fun initialize(config: AsrConfig) = session.initialize(config)
            override fun acceptPcm(frame: PcmFrame) { resampler.accept(frame)?.let(session::acceptPcm) }
            override fun flushSegment() { session.flushSegment(); resampler.reset() }
            override fun discardPendingAudio() { session.discardPendingAudio(); resampler.reset() }
            override fun close() = session.close()
        }
        try {
            tracked.initialize(config)
            SessionAsrBinding(model, config, SessionAsrSink(sessionId, config, tracked, onFailure, onOverload)) { }
        } catch (error: Throwable) { tracked.close(); throw error }
    }

    fun warmupAsync() {
        warmupExecutor.execute {
            try {
                recoverLeasesOnce()
            } catch (error: Throwable) {
                warmup.markFailed(null, "模型租约恢复失败：${error.message ?: error.javaClass.simpleName}")
                return@execute
            }
            val selected = repository.current()?.takeIf { it.modelId == MODEL_ID && it.modelVersion == MODEL_VERSION }
            if (selected == null) { warmup.markIdle("请导入新的本地语音模型包"); return@execute }
            warmup.markLoading(selected.installationId)
            try {
                synchronized(this) {
                    if (clients == 0 && activeSessions == 0) return@execute
                    val model = resolveModel(selected.installationId)
                    val shared = ensureRuntime(model)
                    if (activeSessions == 0) {
                        val probe = shared.newSession("warmup", { }, { }, { })
                        try { probe.initialize(AsrConfig(model)) } finally { probe.close() }
                    }
                    warmup.markReady(selected.installationId)
                }
            } catch (error: Throwable) {
                warmup.markFailed(selected.installationId, error.message ?: error.javaClass.simpleName)
            }
        }
    }

    /**
     * 进程重启后释放上一进程遗留的租约并收敛 pending-delete。
     *
     * 录音会话不跨进程存活，因此重启时没有任何租约仍有效；有活动会话时绝不释放，等它们结束后
     * 下一次预热再执行。损坏的索引/租约文件向上抛，由预热状态真实暴露而不是静默当成空。
     */
    private fun recoverLeasesOnce() {
        if (recoveredLeases.get()) return
        synchronized(this) {
            if (clients == 0 && activeSessions == 0) return
            if (activeSessions > 0) return
            check(recoveredLeases.compareAndSet(false, true)) { "模型租约恢复重复执行" }
            repository.recover(emptySet())
        }
    }

    @Synchronized
    fun select(installationId: String) {
        resolveModel(installationId)
        check(activeSessions == 0) { "会话使用中不可切换模型" }
        repository.select(installationId)
        invalidateEngine("model.select")
    }

    @Synchronized
    fun invalidateEngine(reason: String) {
        check(activeSessions == 0) { "会话使用中不可释放模型" }
        rebuildReason = reason
        closeRuntime()
    }

    private fun closeRuntime() {
        val previous = runtime
        runtime = null
        runtimeInstallationId = null
        try { previous?.close() } finally {
            runtimeLeaseId?.let(repository::releaseLease)
            runtimeLeaseId = null
        }
    }

    @Synchronized
    fun releaseClient() {
        check(clients > 0)
        clients--
        if (clients == 0 && activeSessions == 0) closeRuntime()
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        warmupExecutor.shutdown()
        importExecutor.shutdown()
        if (activeSessions == 0) closeRuntime()
    }

    private val importing = java.util.concurrent.atomic.AtomicBoolean(false)
    private val importExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { task ->
        Thread(task, "echofold-model-import").apply { isDaemon = true }
    }

    fun importBundleTreeAsync(tree: Uri, completion: (Result<com.echofold.asr.repository.InstalledModel>) -> Unit) {
        check(importing.compareAndSet(false, true)) { "模型导入正在进行" }
        importExecutor.execute {
            val result = runCatching { importBundleTree(tree) }
            importing.set(false)
            android.os.Handler(android.os.Looper.getMainLooper()).post { completion(result) }
        }
    }

    private fun importBundleTree(tree: Uri): com.echofold.asr.repository.InstalledModel {
        val archive = File(context.cacheDir, "local-speech-${System.nanoTime()}.zip")
        var verifiedSize = 0L
        try {
            ZipOutputStream(archive.outputStream().buffered()).use { zip ->
                for (spec in FILES.values) {
                    zip.putNextEntry(ZipEntry(spec.path).apply { time = 0L })
                    val document = findDocument(tree, spec.path)
                    val digest = MessageDigest.getInstance("SHA-256")
                    var bytes = 0L
                    context.contentResolver.openInputStream(document)?.use { input ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            bytes += count
                            require(bytes <= spec.size) { "${spec.path} 超过固定大小，拒绝导入。" }
                            digest.update(buffer, 0, count)
                            zip.write(buffer, 0, count)
                        }
                    } ?: error("无法读取 ${spec.path}；源文件未修改。")
                    require(bytes == spec.size && digest.digest().joinToString("") { "%02x".format(it) } == spec.sha256) {
                        "${spec.path} 大小或 SHA-256 与固定 revision 不符；源文件未修改。"
                    }
                    // 仅全部工件校验通过后，才允许安装已生成的归档。
                    verifiedSize += bytes
                    zip.closeEntry()
                }
            }
            val manifest = ModelManifest(
                modelId = MODEL_ID, version = MODEL_VERSION, signatureGeneration = 1,
                channel = ModelChannel.MANUAL, runtimeMinVersion = RUNTIME_VERSION, abi = listOf("arm64-v8a"),
                url = SOURCES.getValue("SenseVoiceSmall"),
                sha256 = archive.sha256Hex(), compressedSize = archive.length(), extractedSize = verifiedSize,
                license = LICENSE, capabilities = listOf("segmented", "zh", "en", "cpu", "speaker-embedding"),
            )
            val verified = verifier.verifyManual(manifest, archive.sha256Hex(), userConfirmed = true)
            val installed = installer.importManual(verified, archive)
            synchronized(this) {
                check(!closed && activeSessions == 0) { "会话使用中不能切换模型，请结束后重新导入" }
                repository.install(installed, select = true)
                invalidateEngine("model.import")
            }
            return checkNotNull(repository.find(InstallationIds.of(manifest)))
        } finally { archive.delete() }
    }

    private fun findDocument(tree: Uri, path: String): Uri {
        var parent = DocumentsContract.getTreeDocumentId(tree)
        for (part in path.split('/')) {
            val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
            parent = context.contentResolver.query(children,
                arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null, null, null)?.use { cursor ->
                var found: String? = null
                while (cursor.moveToNext()) {
                    if (cursor.getString(1) == part) { found = cursor.getString(0); break }
                }
                found
            } ?: error("模型根目录缺少 $path；请选择直接包含四个模型文件的目录。")
        }
        return DocumentsContract.buildDocumentUriUsingTree(tree, parent)
    }

    companion object {
        private var instance: BuiltinLocalSpeechBundle? = null

        @Synchronized
        fun acquire(context: Context): BuiltinLocalSpeechBundle {
            val bundle = instance ?: BuiltinLocalSpeechBundle(context.applicationContext).also { instance = it }
            synchronized(bundle) { bundle.clients++ }
            return bundle
        }

        const val RUNTIME_VERSION = "1.13.6"
        const val MODEL_ID = "sensevoice-int8-silero-eres2net"
        const val MODEL_VERSION = "1.0.0"
        const val REVISION = "2365baeacb507f821a0c8120fcee3d484dba7a07"
        const val SPEAKER_REVISION = "0743f301363dec56491a490f6d6cbc9d67f9a3bf"
        const val LICENSE = "FunASR-Model-License-1.1 AND MIT AND Apache-2.0"
        val LICENSE_URLS = listOf(
            "https://github.com/modelscope/FunASR/blob/c1e3018bf0b16ac10d40fe7cf902cafd624ee4dd/MODEL_LICENSE",
            "https://github.com/snakers4/silero-vad/blob/master/LICENSE",
            "https://github.com/modelscope/3D-Speaker/blob/main/LICENSE",
        )
        val SOURCES = linkedMapOf(
            "SenseVoiceSmall" to "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/tree/$REVISION",
            "Silero VAD" to "https://api.github.com/repos/k2-fsa/sherpa-onnx/releases/assets/271935959",
            "3D-Speaker ERes2Net base zh-cn 16k" to "https://huggingface.co/csukuangfj/speaker-embedding-models/blob/$SPEAKER_REVISION/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx",
        )
        val FILES = linkedMapOf(
            "model.int8.onnx" to FileSpec("model.int8.onnx", 239233841L, "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"),
            "tokens.txt" to FileSpec("tokens.txt", 315894L, "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"),
            "silero_vad.onnx" to FileSpec("silero_vad.onnx", 643854L, "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"),
            "speaker.onnx" to FileSpec("speaker.onnx", 39593761L, "1a331345f04805badbb495c775a6ddffcdd1a732567d5ec8b3d5749e3c7a5e4b"),
        )
    }

    data class FileSpec(val path: String, val size: Long, val sha256: String)
}