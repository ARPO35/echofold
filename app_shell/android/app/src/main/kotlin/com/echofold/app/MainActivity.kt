package com.echofold.app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.echofold.app.playback.PlaybackScratchBridge
import com.echofold.app.recordings.AndroidChunkProbe
import com.echofold.app.recordings.AndroidExportProductVerifier
import com.echofold.app.recordings.AudioExportCoordinator
import com.echofold.app.recordings.CaptureSessionAccess
import com.echofold.app.recordings.DeletionTombstones
import com.echofold.app.recordings.Media3AudioExporter
import com.echofold.app.recordings.RecordingChannelException
import com.echofold.app.recordings.RecordingSessionService
import com.echofold.core.asr.AsrEvents
import com.echofold.core.asr.AsrEventJson
import com.echofold.capture.command.RecordingCommandType
import com.echofold.capture.service.RecordingBridge
import com.echofold.capture.service.RecordingForegroundService
import com.echofold.capture.service.SessionAsrRegistry
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.session.FileSessionStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

/** Activity 只桥接命令与权限；麦克风资源由前台服务独立拥有。 */
class MainActivity : FlutterActivity() {
    private var visible = false
    private var modelImportResult: MethodChannel.Result? = null
    private lateinit var models: BuiltinXAsrBundle
    private lateinit var rerecognition: RerecognitionBridge
    private lateinit var recordings: RecordingSessionService
    private lateinit var mediaExporter: Media3AudioExporter
    private lateinit var exports: AudioExportCoordinator
    private lateinit var playbackScratch: PlaybackScratchBridge
    private var permissionResult: MethodChannel.Result? = null
    private var sessionListener: ((Map<String, Any?>) -> Unit)? = null
    private val commandResults = LinkedHashMap<String, MethodChannel.Result>()
    private var amplitudeListener: ((List<Map<String, Any?>>) -> Unit)? = null
    private val asrHandler = Handler(Looper.getMainLooper())
    private var asrSink: EventChannel.EventSink? = null
    private val asrDelivery = object : Runnable {
        override fun run() {
            val sink = asrSink ?: return
            try {
                AsrEvents.buffer.deliver { sink.success(AsrEventJson.toChannelMap(it)) }
                SessionAsrRegistry.events.retryPending()
            } catch (error: Exception) {
                asrSink = null
                sink.error("ASR_DELIVERY_FAILED", "转写事件投递失败", null)
                return
            }
            asrHandler.postDelayed(this, 50)
        }
    }

    override fun onResume() { super.onResume(); visible = true; sessionListener?.invoke(RecordingBridge.snapshot) }
    override fun onPause() { visible = false; super.onPause() }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        models = BuiltinXAsrBundle.acquire(applicationContext)
        val recordingRoot = File(filesDir, "recording")
        rerecognition = RerecognitionBridge(
            { FileSessionStore(File(recordingRoot, "sessions.json")) },
            { FileChunkRepository(File(recordingRoot, "chunks.json")) },
            models::resolveModel,
            models::acquireEngine,
        )
        SessionAsrRegistry.register(models.sessionFactory)
        // 启动预加载：立即异步初始化已选模型，不阻塞界面，不改变 available 判定。
        models.warmupAsync()
        // 录音目录：删除/导出与录音共享同一进程内闸门；启动对账在后台执行，不阻塞界面。
        recordings = RecordingSessionService(
            recordingRoot,
            DeletionTombstones(File(recordingRoot, "tombstones.json")),
            AndroidChunkProbe(),
            CaptureSessionAccess,
            hasActiveTask = rerecognition::hasActiveTask,
            mainPost = { runnable -> runOnUiThread(runnable) },
        )
        mediaExporter = Media3AudioExporter(applicationContext)
        exports = AudioExportCoordinator(
            recordingRoot,
            File(cacheDir, "exports"),
            mediaExporter,
            AndroidExportProductVerifier(),
            CaptureSessionAccess,
            { runnable -> runOnUiThread(runnable) },
        )
        recordings.submit({ recordings.reconcile() }) { outcome ->
            outcome.exceptionOrNull()?.let { error ->
                android.util.Log.w("EchoFold", "录音启动对账失败：${error.message}", error)
            }
        }
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        playbackScratch = PlaybackScratchBridge(applicationContext)
        playbackScratch.attach(messenger)
        EventChannel(messenger, "com.echofold.app/asr_events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                asrHandler.removeCallbacks(asrDelivery)
                asrSink = events
                asrHandler.post(asrDelivery)
            }
            override fun onCancel(arguments: Any?) {
                asrSink = null
                asrHandler.removeCallbacks(asrDelivery)
            }
        })
        EventChannel(messenger, "com.echofold.app/session_events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sessionListener = { events.success(it) }
                RecordingBridge.sessionListener = sessionListener
                events.success(RecordingBridge.snapshot)
            }
            override fun onCancel(arguments: Any?) {
                if (RecordingBridge.sessionListener === sessionListener) RecordingBridge.sessionListener = null
                sessionListener = null
            }
        })
        EventChannel(messenger, "com.echofold.app/amplitude_events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                amplitudeListener = { batch: List<Map<String, Any?>> -> events.success(batch) }
                RecordingBridge.amplitudeListener = amplitudeListener
            }
            override fun onCancel(arguments: Any?) {
                if (RecordingBridge.amplitudeListener === amplitudeListener) RecordingBridge.amplitudeListener = null
                amplitudeListener = null
            }
        })
        MethodChannel(messenger, "com.echofold.app/platform").setMethodCallHandler { call, result ->
            if (rerecognition.handle(call, result)) return@setMethodCallHandler
            when (call.method) {
                "model.status" -> try {
                    result.success(models.status())
                } catch (error: Exception) {
                    result.error("MODEL_STATUS_FAILED", error.message ?: "模型状态不可读", null)
                }
                "model.import" -> {
                    if (modelImportResult != null) result.error("IMPORT_BUSY", "模型导入正在进行", null)
                    else {
                        modelImportResult = result
                        try { launchModelTreePicker() } catch (error: Exception) {
                            modelImportResult = null
                            result.error("MODEL_IMPORT_FAILED", "无法打开模型目录：${error.message}", null)
                        }
                    }
                }
                "model.select" -> try {
                    val id = call.argument<String>("installationId") ?: error("缺少 installationId")
                    // 选择新安装不改变已存在会话的固定身份；运行中的租约由 bundle 保护。
                    models.select(id)
                    models.warmupAsync()
                    result.success(models.status())
                } catch (error: Exception) { result.error("MODEL_SELECTION_FAILED", error.message, null) }
                "model.delete" -> {
                    val id = call.argument<String>("installationId")
                    if (id.isNullOrBlank()) result.error("INVALID_ARGUMENT", "缺少 installationId", null)
                    else try {
                        result.success(models.deleteInstallation(id))
                    } catch (error: Exception) { modelPlatformError(result, error, "MODEL_DELETE_FAILED") }
                }
                "model.rollback" -> try {
                    val target = models.rollback(call.argument<String>("installationId"))
                    result.success(models.status() + ("rolledBackInstallationId" to target.installationId))
                } catch (error: Exception) { modelPlatformError(result, error, "MODEL_ROLLBACK_FAILED") }
                "model.retry" -> try {
                    models.retryWarmup()
                    result.success(models.status())
                } catch (error: Exception) { modelPlatformError(result, error, "MODEL_RETRY_FAILED") }
                "recordings.list" -> try {
                    result.success(recordings.list())
                } catch (error: Exception) { recordingsPlatformError(result, error) }
                "recordings.delete" -> {
                    val sessionId = call.argument<String>("sessionId")
                    if (sessionId.isNullOrBlank()) result.error("INVALID_ARGUMENT", "缺少 sessionId", null)
                    else runRecordingWrite(result) { recordings.delete(sessionId) }
                }
                "recordings.ackDeletion" -> {
                    val sessionId = call.argument<String>("sessionId")
                    if (sessionId.isNullOrBlank()) result.error("INVALID_ARGUMENT", "缺少 sessionId", null)
                    else runRecordingWrite(result) { recordings.ackDeletion(sessionId) }
                }
                "recordings.exportAudio" -> {
                    val sessionId = call.argument<String>("sessionId")
                    val exportId = call.argument<String>("exportId")
                    val allowReencode = call.argument<Boolean>("allowReencode") ?: false
                    if (sessionId.isNullOrBlank() || exportId.isNullOrBlank()) {
                        result.error("INVALID_ARGUMENT", "缺少 sessionId 或 exportId", null)
                    } else try {
                        exports.export(sessionId, exportId, allowReencode) { outcome ->
                            outcome.fold(
                                { product -> try { result.success(product) } catch (_: Exception) { } },
                                { error -> recordingsPlatformError(result, error) },
                            )
                        }
                    } catch (error: Exception) { recordingsPlatformError(result, error) }
                }
                "recordings.cancelExport" -> {
                    val exportId = call.argument<String>("exportId")
                    if (exportId.isNullOrBlank()) result.error("INVALID_ARGUMENT", "缺少 exportId", null)
                    else result.success(mapOf("exportId" to exportId, "cancelRequested" to exports.cancel(exportId)))
                }
                "recording.snapshot" -> result.success(RecordingBridge.snapshot)
                "recording.reopen" -> {
                    val id = call.argument<String>("commandId")
                    val validId = try { id != null && UUID.fromString(id).toString().equals(id, true) } catch (_: IllegalArgumentException) { false }
                    val sessionId = call.argument<String>("sessionId")
                    val asrStartSeq = (call.argument<Number>("asrStartSeq") ?: 0L).toLong()
                    when {
                        !validId || sessionId.isNullOrBlank() ->
                            result.error("INVALID_ARGUMENT", "请提供有效 commandId 和 sessionId", null)
                        !visible -> result.error("FOREGROUND_UNAVAILABLE", "请回到录音页面后操作", null)
                        else -> {
                            val commandId = checkNotNull(id)
                            val sid = checkNotNull(sessionId)
                            val reserved = RecordingBridge.reserve(commandId) { snapshot, code, message ->
                                commandResults.remove(commandId)
                                if (code == null) result.success(snapshot) else result.error(code, message, snapshot)
                            }
                            if (reserved) {
                                commandResults[commandId] = result
                                try {
                                    val launched = startService(
                                        RecordingForegroundService.reopenIntent(this, commandId, sid, asrStartSeq))
                                    check(launched != null) { "系统未启动录音服务" }
                                } catch (error: Exception) {
                                    RecordingBridge.complete(commandId, "FOREGROUND_UNAVAILABLE", "无法发送打开命令：${error.message}")
                                }
                            }
                        }
                    }
                }
                "recording.flushAsr" -> {
                    val sessionId = call.argument<String>("sessionId")
                    if (sessionId.isNullOrBlank()) result.error("INVALID_ARGUMENT", "缺少 sessionId", null)
                    else awaitAsrDrain(sessionId, result)
                }
                "permission.microphone" -> requestMicrophone(result)
                "app.settings" -> try {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
                    result.success(mapOf("opened" to true))
                } catch (error: Exception) { result.error("SETTINGS_UNAVAILABLE", "无法打开应用设置：${error.message}", null) }
                "recording.start", "recording.command" -> {
                    val id = call.argument<String>("commandId")
                    val validId = try { id != null && UUID.fromString(id).toString().equals(id, true) } catch (_: IllegalArgumentException) { false }
                    val start = call.method == "recording.start"
                    val onlyRecording = call.argument<Boolean>("onlyRecording") ?: true
                    val type = if (start) RecordingCommandType.START else
                        RecordingCommandType.entries.firstOrNull { it.name == call.argument<String>("command") && it != RecordingCommandType.START }
                    when {
                        !validId || type == null -> result.error("INVALID_ARGUMENT", "请提供有效 commandId 和录音命令", null)
                        start && !onlyRecording && models.status()["available"] != true -> result.error("MODEL_UNAVAILABLE", "请先安装并选择可用模型，或选择仅录音", models.status())
                        (start || type == RecordingCommandType.RESUME) && !visible -> result.error("FOREGROUND_UNAVAILABLE", "请回到录音页面后操作", null)
                        start && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED -> result.error("MIC_PERMISSION_DENIED", "请先授予麦克风权限", null)
                        else -> {
                            val commandId = checkNotNull(id)
                            val reserved = RecordingBridge.reserve(commandId) { snapshot, code, message ->
                                commandResults.remove(commandId)
                                if (code == null) result.success(snapshot) else result.error(code, message, snapshot)
                            }
                            if (reserved) {
                                commandResults[commandId] = result
                                try {
                                    val intent = RecordingForegroundService.commandIntent(this, commandId, type,
                                        if (start) UUID.randomUUID().toString() else null, onlyRecording = onlyRecording)
                                    // 只有 START 需要系统前台服务时限；OPEN/RESUME/PAUSE/STOP 投给已存活的服务。
                                    // RESUME 是否提升麦克风前台由服务主线程按已打开 PAUSED 会话决定，
                                    // 这里若用 startForegroundService，非法/过期 RESUME 会被迫留下前台空壳。
                                    val launched = if (start) startForegroundService(intent) else startService(intent)
                                    check(launched != null) { "系统未启动录音服务" }
                                } catch (error: Exception) {
                                    RecordingBridge.complete(commandId, "FOREGROUND_UNAVAILABLE", "无法发送录音命令：${error.message}")
                                }
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != MODEL_TREE_REQUEST) return
        val pending = modelImportResult ?: return
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            modelImportResult = null
            pending.error("IMPORT_CANCELLED", "已取消模型导入", null)
            return
        }
        try {
            contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            models.importBundleTreeAsync(uri) { imported ->
                if (modelImportResult !== pending) return@importBundleTreeAsync
                modelImportResult = null
                imported.fold(
                    onSuccess = { model ->
                        // 导入完成即预热新选择的模型，下一次实时转写无需再等加载。
                        models.warmupAsync()
                        pending.success(models.status().plus("importedInstallationId" to model.installationId))
                    },
                    onFailure = { error -> pending.error("MODEL_IMPORT_FAILED", error.message ?: "模型导入失败", models.status()) },
                )
            }
        } catch (error: Exception) {
            modelImportResult = null
            pending.error("MODEL_IMPORT_FAILED", error.message ?: "模型导入失败", models.status())
        }
    }

    private fun launchModelTreePicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(intent, MODEL_TREE_REQUEST)
    }

    /** 会改写索引的录音目录操作在同一后台线程串行执行，结果回主线程。 */
    private fun runRecordingWrite(result: MethodChannel.Result, block: () -> Map<String, Any?>) {
        try {
            recordings.submit(block) { outcome ->
                outcome.fold(
                    { value -> try { result.success(value) } catch (_: Exception) { } },
                    { error -> recordingsPlatformError(result, error) },
                )
            }
        } catch (error: Exception) {
            recordingsPlatformError(result, error)
        }
    }

    private fun recordingsPlatformError(result: MethodChannel.Result, error: Throwable) {
        val code = when (error) {
            is RecordingChannelException -> error.code
            is IllegalArgumentException -> "INVALID_ARGUMENT"
            else -> "RECORDINGS_UNAVAILABLE"
        }
        try {
            result.error(code, error.message ?: "录音目录操作失败", null)
        } catch (_: Exception) {
            // Activity 已销毁时结果通道不可用；错误已由原生状态与墓碑持久化保留。
        }
    }

    private fun modelPlatformError(result: MethodChannel.Result, error: Throwable, fallback: String) {
        val code = (error as? ModelOperationException)?.code ?: fallback
        try {
            result.error(code, error.message ?: "模型操作失败", models.status())
        } catch (_: Exception) {
        }
    }

    /**
     * 保存当前录音前等待该会话最后一个 ASR 事件已经交给 Flutter。
     *
     * 停止时原生会同步产生最后 FINAL 并进入共享缓冲；本方法只等交付循环清空该会话，
     * 再额外保持两个 20ms 静默周期，避免把“刚发出、Dart 尚未处理”当成已落盘。
     */
    private fun awaitAsrDrain(sessionId: String, result: MethodChannel.Result) {
        val deadline = SystemClock.elapsedRealtime() + 4_000L
        var quiet = 0
        val task = object : Runnable {
            override fun run() {
                val pending = SessionAsrRegistry.events.pendingFor(sessionId)
                if (pending == 0) quiet++ else quiet = 0
                if (quiet >= 2) {
                    result.success(mapOf("sessionId" to sessionId, "drained" to true))
                    return
                }
                if (SystemClock.elapsedRealtime() >= deadline) {
                    result.success(mapOf("sessionId" to sessionId, "drained" to false))
                    return
                }
                asrHandler.postDelayed(this, 20L)
            }
        }
        asrHandler.post(task)
    }

    private fun requestMicrophone(result: MethodChannel.Result) {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            result.success(mapOf("granted" to true, "permanentlyDenied" to false)); return
        }
        if (!visible) { result.error("FOREGROUND_UNAVAILABLE", "请回到应用后授予麦克风权限", null); return }
        if (permissionResult != null) { result.error("PERMISSION_PENDING", "麦克风权限请求仍在等待系统结果", null); return }
        permissionResult = result
        try { requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MICROPHONE_REQUEST) } catch (error: Exception) {
            permissionResult = null
            result.error("PERMISSION_UNAVAILABLE", "无法打开麦克风权限请求：${error.message}", null)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != MICROPHONE_REQUEST) return
        val granted = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        permissionResult?.success(mapOf("granted" to granted,
            "permanentlyDenied" to (!granted && !shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO))))
        permissionResult = null
    }

    override fun onDestroy() {
        asrSink = null
        asrHandler.removeCallbacks(asrDelivery)
        if (RecordingBridge.sessionListener === sessionListener) RecordingBridge.sessionListener = null
        if (RecordingBridge.amplitudeListener === amplitudeListener) RecordingBridge.amplitudeListener = null
        permissionResult?.error("ACTIVITY_DESTROYED", "权限页面已重建，请重新请求权限", null)
        permissionResult = null
        modelImportResult?.error("ACTIVITY_DESTROYED", "模型导入页面已关闭，请重新查看模型状态", null)
        modelImportResult = null
        commandResults.keys.toList().forEach { id ->
            RecordingBridge.cancelPending(id, "ACTIVITY_DESTROYED", "录音页面已重建，请重新获取录音状态")
        }
        commandResults.clear()
        if (::exports.isInitialized) exports.dispose()
        if (::mediaExporter.isInitialized) mediaExporter.close()
        if (::recordings.isInitialized) recordings.dispose()
        if (::rerecognition.isInitialized) rerecognition.close()
        if (::models.isInitialized) models.releaseClient()
        if (::playbackScratch.isInitialized) playbackScratch.close()
        super.onDestroy()
    }

    companion object { private const val MICROPHONE_REQUEST = 4712; private const val MODEL_TREE_REQUEST = 4713 }
}
