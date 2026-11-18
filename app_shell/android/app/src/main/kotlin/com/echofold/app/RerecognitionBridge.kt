package com.echofold.app

import android.os.Handler
import android.os.Looper
import com.echofold.asr.engine.LocalSpeechSegment
import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.ModelRef
import com.echofold.core.asr.engine.PcmFrame
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState
import com.echofold.core.rerecognition.RerecognitionRequest
import com.echofold.core.session.FileSessionStore
import com.echofold.core.session.SessionConfigHash
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CancellationException
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 手动重识别只返回候选结果；Dart 的真实版本事务是唯一提交者，不创建第二份 L0/版本库。
 * 引擎工厂必须按固定安装取租约，并与实时识别共享互斥门；活动录音时由工厂明确拒绝。
 */
internal class RerecognitionBridge(
    private val sessionStore: () -> FileSessionStore,
    private val chunks: () -> FileChunkRepository,
    private val resolveModel: (String) -> ModelRef,
    private val acquireEngine: (String, ModelRef, (LocalSpeechSegment) -> Unit) -> AsrEngine,
) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val pending = mutableMapOf<Pair<String, String>, Pending>()
    private var closed = false
    private val executor = ThreadPoolExecutor(
        1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(16),
        { task -> Thread(task, "echofold-rerecognition").apply { isDaemon = true } },
    )

    /** 该会话是否仍有重识别任务在读取音频；删除/导出前用它避免与解码并发。 */
    fun hasActiveTask(sessionId: String): Boolean =
        synchronized(lock) { pending.keys.any { it.first == sessionId } }

    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        if (call.method != "model.rerecognize" && call.method != "model.cancelRerecognition") return false
        try {
            val args = call.arguments as? Map<*, *> ?: error("重识别参数必须是对象")
            val key = string(args, "sessionId") to string(args, "segmentId")
            if (call.method == "model.cancelRerecognition") {
                val task = synchronized(lock) { pending[key] }
                val cancelled = task?.cancel() ?: false
                result.success(cancelled)
                return true
            }
            val input = RerecognitionInput(
                key.first, key.second, integer(args, "capturedStartMs"), integer(args, "capturedEndMs"),
                strings(args, "chunkIds"), strings(args, "sourceFinalIds"),
            )
            val task = Pending(result)
            synchronized(lock) {
                check(!closed) { "重识别通道已关闭" }
                if (pending.containsKey(key)) {
                    result.error("SEGMENT_BUSY", "该段重识别仍在执行或释放资源", null)
                    return true
                }
                pending[key] = task
                try {
                    executor.execute {
                        try {
                            task.checkCancelled()
                            // 仓储会缓存快照；每个后台请求重新打开，看到前台服务最新封存结果。
                            val processor = RerecognitionProcessor(sessionStore(), chunks(), resolveModel, acquireEngine)
                            val output = processor.transcribe(input, task::checkCancelled)
                            task.checkCancelled()
                            task.finish { result.success(output) }
                        } catch (_: CancellationException) {
                            task.cancel()
                        } catch (error: Exception) {
                            task.finish { result.error("RERECOGNITION_FAILED", error.message ?: "本地重识别失败", null) }
                        } finally {
                            synchronized(lock) { pending.remove(key) }
                        }
                    }
                } catch (error: RejectedExecutionException) {
                    pending.remove(key)
                    task.finish { result.error("RERECOGNITION_QUEUE_FULL", "重识别队列已满或已关闭", null) }
                }
            }
        } catch (error: Exception) {
            result.error("RERECOGNITION_INVALID_REQUEST", error.message, null)
        }
        return true
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            pending.values.forEach { it.cancel() }
            // 不在主线程等待 native 推理；后台 finally 负责释放解码器和租约。
            executor.shutdown()
        }
    }

    private inner class Pending(private val result: MethodChannel.Result) {
        private val cancelled = AtomicBoolean(false)
        private val completed = AtomicBoolean(false)

        fun checkCancelled() {
            if (cancelled.get()) throw CancellationException("重识别已取消")
        }

        fun cancel(): Boolean {
            if (!completed.compareAndSet(false, true)) return false
            cancelled.set(true)
            main.post { result.error("RERECOGNITION_CANCELLED", "重识别已取消，原版本保持不变", null) }
            return true
        }

        fun finish(deliver: () -> Unit) {
            if (completed.compareAndSet(false, true)) main.post { deliver() }
        }
    }

    private fun string(args: Map<*, *>, key: String): String =
        (args[key] as? String)?.takeIf { it.isNotBlank() } ?: error("$key 必须为非空字符串")

    private fun integer(args: Map<*, *>, key: String): Long = when (val value = args[key]) {
        is Int -> value.toLong()
        is Long -> value
        else -> error("$key 必须为整数")
    }

    private fun strings(args: Map<*, *>, key: String): List<String> =
        (args[key] as? List<*>)?.map { it as? String ?: error("$key 必须为字符串数组") }
            ?: error("$key 必须为字符串数组")
}

internal data class RerecognitionInput(
    val sessionId: String,
    val segmentId: String,
    val capturedStartMs: Long,
    val capturedEndMs: Long,
    val chunkIds: List<String>,
    val sourceFinalIds: List<String>,
) {
    init {
        require(sessionId.isNotBlank() && segmentId.isNotBlank()) { "会话与段标识不能为空" }
        require(capturedStartMs >= 0 && capturedEndMs > capturedStartMs) { "重识别区间必须非空" }
        require(chunkIds.isNotEmpty() && chunkIds.all { it.isNotBlank() } && chunkIds.distinct().size == chunkIds.size) {
            "音频块引用必须非空且不能重复"
        }
        require(sourceFinalIds.all { it.isNotBlank() } && sourceFinalIds.distinct().size == sourceFinalIds.size) {
            "来源 FINAL 标识不能空白或重复"
        }
    }
}

/** 可独立验证的只读执行路径：先完整校验仓储，再取得固定模型租约，最后顺序送入真实引擎。 */
internal class RerecognitionProcessor(
    private val sessions: FileSessionStore,
    private val chunks: FileChunkRepository,
    private val resolveModel: (String) -> ModelRef,
    private val acquireEngine: (String, ModelRef, (LocalSpeechSegment) -> Unit) -> AsrEngine,
    private val decoder: RerecognitionAudioDecoder = AacRerecognitionDecoder(),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    fun transcribe(input: RerecognitionInput, checkCancelled: () -> Unit): Map<String, Any> {
        checkCancelled()
        val session = requireNotNull(sessions.find(input.sessionId)) { "会话不存在" }
        val installation = requireNotNull(session.installationId) { "该会话未固定识别模型，不能改用当前模型" }
        val model = resolveModel(installation)
        require(model.installationId == installation && model.modelId == session.modelId && model.modelVersion == session.modelVersion) {
            "安装模型与会话固定身份不符"
        }
        val config = AsrConfig(model)
        val configHash = requireNotNull(session.asrConfigHash) { "会话缺少固定识别配置" }
        require(SessionConfigHash.of(model, config) == configHash) { "会话识别配置不匹配，不能改用当前配置" }
        val request = RerecognitionRequest(
            input.segmentId, input.sessionId, input.sourceFinalIds, input.capturedStartMs, input.capturedEndMs,
            input.chunkIds, model, configHash, 0,
        )
        val selected = selectChunks(request)
        val text = StringBuilder()
        var previousEnd = request.capturedStartMs
        var accepting = true
        val engine = acquireEngine(request.sessionId, model) { span ->
            if (accepting) {
                checkCancelled()
                require(span.capturedStartMs >= previousEnd && span.capturedEndMs > span.capturedStartMs &&
                    span.capturedEndMs <= request.capturedEndMs) { "识别输出越界或时间顺序非法" }
                require(span.text.isNotBlank()) { "识别输出为空白" }
                text.append(span.text)
                previousEnd = span.capturedEndMs
            }
        }
        try {
            checkCancelled()
            engine.initialize(config)
            val pcm = ShortArray(320)
            var buffered = 0
            var sentSamples = 0L
            var frameIndex = 0L
            fun send() {
                if (buffered == 0) return
                checkCancelled()
                val offsetMs = request.capturedStartMs + sentSamples / 16
                val mono = Math.addExact(session.clockAnchor.monoNs, Math.multiplyExact(offsetMs, 1_000_000L))
                engine.acceptPcm(PcmFrame(request.sessionId, frameIndex++, mono, offsetMs, 16_000, pcm, length = buffered))
                sentSamples += buffered
                buffered = 0
            }
            for (chunk in selected) {
                checkCancelled()
                val chunkStart = requireNotNull(chunk.capturedStartMs)
                val start = maxOf(request.capturedStartMs, chunkStart)
                val end = minOf(request.capturedEndMs, requireNotNull(chunk.capturedEndMs))
                val clip = RerecognitionClipResampler(start - chunkStart, end - start, requireNotNull(chunk.sampleRate)) {
                    pcm[buffered++] = it
                    if (buffered == pcm.size) send()
                }
                decoder.decode(File(requireNotNull(chunk.finalPath)), checkCancelled, clip::accept)
                clip.finish()
            }
            send()
            checkCancelled()
            engine.flushSegment()
            checkCancelled()
            check(text.isNotBlank()) { "该区间未识别出文字；原版本保持不变" }
        } finally {
            // 失败/取消不允许 close 冲刷的迟到回调变成成功结果。
            accepting = false
            engine.close()
        }
        checkCancelled()
        return mapOf(
            "text" to text.toString(), "modelId" to model.modelId, "modelVersion" to model.modelVersion,
            "createdAtUtcMs" to clock(), "capturedStartMs" to request.capturedStartMs,
            "capturedEndMs" to request.capturedEndMs,
            // 回传不可变输入身份，Dart 提交时可拒绝切会话/来源变化的迟到结果。
            "sessionId" to request.sessionId, "segmentId" to request.segmentId,
            "chunkIds" to request.chunkIds, "sourceFinalIds" to request.sourceFinalIds,
        )
    }

    private fun selectChunks(request: RerecognitionRequest): List<AudioChunk> {
        // 只查询本会话；不接受 Dart 路径，也不跨会话按全局 ID 搜索。
        val all = chunks.listBySession(request.sessionId)
        val byId = all.associateBy { it.id }
        val selected = request.chunkIds.map { requireNotNull(byId[it]) { "音频块不属于请求会话：$it" } }
        var cursor = request.capturedStartMs
        var previousSequence = -1
        for (chunk in selected) {
            require(chunk.sessionId == request.sessionId && chunk.chunkSeq > previousSequence) { "音频块采集顺序非法" }
            require(chunk.state == ChunkState.SEALED) { "音频块尚未完成封存，不能重识别" }
            val start = requireNotNull(chunk.capturedStartMs) { "音频块缺少采集起点" }
            val end = requireNotNull(chunk.capturedEndMs) { "音频块缺少采集终点" }
            require(end > start && end > cursor && start <= cursor && cursor < request.capturedEndMs) {
                "音频块没有完整覆盖请求区间"
            }
            if (previousSequence >= 0) require(start == cursor) { "音频块之间存在空隙或重叠" }
            requireNotNull(chunk.sampleRate) { "音频块缺少实际采样率" }
            require(File(requireNotNull(chunk.finalPath)).isFile) { "封存音频文件不存在" }
            cursor = minOf(end, request.capturedEndMs)
            previousSequence = chunk.chunkSeq
        }
        require(cursor == request.capturedEndMs) { "音频块未覆盖完整请求区间" }
        return selected
    }
}
