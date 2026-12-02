package com.echofold.capture.service

import android.Manifest
import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import com.echofold.capture.command.*
import com.echofold.capture.encoder.*
import com.echofold.capture.pcm.AmplitudeSampler
import com.echofold.capture.pcm.SessionAsrBinding
import com.echofold.capture.pcm.SessionAsrEventPublisher
import com.echofold.core.session.SessionConfigHash
import com.echofold.capture.pipeline.*
import com.echofold.capture.session.RecordingController
import com.echofold.capture.session.RecordingEnvironment
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.model.*
import com.echofold.core.session.FileSessionStore
import java.io.File
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** 前台服务是麦克风与文件生命周期的唯一所有者，页面销毁不发送 STOP。 */
class RecordingForegroundService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private val worker = ScheduledThreadPoolExecutor(1)
    private val bus = RecordingCommandBus()
    private lateinit var controller: RecordingController
    private lateinit var sessions: FileSessionStore
    private lateinit var chunks: FileChunkRepository
    private lateinit var root: File
    private var sessionId: String? = null
    private var capturedMs = 0L
    /** 续录旧会话时的已有音频尾部；新块/事件都从此绝对毫秒继续。 */
    private var capturedBaseMs = 0L
    /** 主线程读取的最近已发布会话快照；RESUME 是否需要提升前台只看它，避免跨线程读状态机。 */
    @Volatile private var foregroundSession = ForegroundSession(null, SessionStatus.IDLE)
    /** 打开但尚未续录时持有的读租约：阻止删除，同时允许回听/波形读取。 */
    private var openLease: SessionAccess.ReadLease? = null
    /** 打开旧会话时固定但延迟到首次 RESUME 才创建 ASR 的尾部序号。 */
    private var reopenAsrStartSeq = 0L
    private var reopenExpectedModelId: String? = null
    private var reopenExpectedModelVersion: String? = null
    private var reopenExpectedConfigHash: String? = null
    private var onlyRecording = true
    private var errorMessage: String? = null
    private var errorCode: String? = null
    @Volatile private var foregroundReady = false
    @Volatile private var destroyed = false
    private var asrBinding: SessionAsrBinding? = null
    private var pipeline: RecordingPipeline? = null
    private val delivery = object : Runnable {
        override fun run() {
            RecordingBridge.deliver()
            main.postDelayed(this, 100L)
        }
    }

    /** 不可变会话快照：主线程一次读取即得到一致的 `(sessionId, status)`。 */
    private data class ForegroundSession(val sessionId: String?, val status: SessionStatus)

    override fun onCreate() {
        super.onCreate()
        root = File(filesDir, "recording")
        controller = RecordingController(Environment())
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "录音状态", NotificationManager.IMPORTANCE_LOW).apply {
                description = "录音进行中的常驻状态提示"; setShowBadge(false)
            })
        main.post(delivery)
        worker.scheduleAtFixedRate({
            try {
                pipeline?.let { capturedMs = it.capturedMs }
                if (asrBinding != null) SessionAsrRegistry.events.takeFailure()?.let { fail(it) }
                publish()
            } catch (error: Exception) { fail(error) }
        }, 250, 250, TimeUnit.MILLISECONDS)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = intent?.getStringExtra(EXTRA_COMMAND_ID)
        val type = RecordingCommandType.entries.firstOrNull { it.name == intent?.getStringExtra(EXTRA_COMMAND_TYPE) }
        if (id.isNullOrBlank() || type == null || intent.action != ACTION_COMMAND) {
            // 无效或系统重投 Intent 不得结束现有录音，也不自动恢复。
            if (sessionId == null) stopSelf(startId)
            return START_NOT_STICKY
        }
        val command = RecordingCommand(id, type)
        val submission = bus.enqueue(command)
        if (submission !is CommandSubmission.Accepted) {
            if (submission is CommandSubmission.Duplicate && submission.result != null) {
                RecordingBridge.complete(id, submission.result.error?.name, submission.result.error?.name)
            } else if (submission == CommandSubmission.Full) RecordingBridge.complete(id, "COMMAND_BUSY", "录音命令繁忙，请稍后重试")
            return START_NOT_STICKY
        }
        val state = foregroundSession
        var promotedForResume = false
        if (ForegroundPromotion.requires(foregroundReady, type, state.sessionId, state.status)) {
            val granted = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                completeForegroundFailure(command, "MIC_PERMISSION_DENIED", "请先授予麦克风权限", state.status, startId)
                return START_NOT_STICKY
            }
            try {
                startForeground(NOTIFICATION_ID, notification("正在准备录音"), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
                foregroundReady = true
                promotedForResume = type == RecordingCommandType.RESUME
            } catch (error: Exception) {
                completeForegroundFailure(command, "FOREGROUND_UNAVAILABLE",
                    error.message ?: "无法启动麦克风前台服务，请从可见页面重试", state.status, startId)
                return START_NOT_STICKY
            }
        }
        val requestedSession = intent.getStringExtra(EXTRA_SESSION_ID)
        val onlyRecording = intent.getBooleanExtra(EXTRA_ONLY_RECORDING, true)
        val asrStartSeq = intent.getLongExtra(EXTRA_ASR_START_SEQ, 0L)
        if (type == RecordingCommandType.OPEN) {
            worker.execute { openExisting(command, requestedSession, asrStartSeq, startId) }
            return START_NOT_STICKY
        }
        worker.execute { execute(command, requestedSession, onlyRecording, startId, promotedForResume) }
        return START_NOT_STICKY
    }

    /**
     * 前台提升失败：START 保持原语义回 IDLE 并结束服务；RESUME 保留原 PAUSED 会话与访问登记，
     * 只回报真实错误，绝不 stopSelf 或清空旧会话，用户修正权限/系统限制后可直接重试。
     */
    private fun completeForegroundFailure(
        command: RecordingCommand,
        code: String,
        message: String,
        previousStatus: SessionStatus,
        startId: Int,
    ) {
        val start = command.type == RecordingCommandType.START
        val error = if (code == "MIC_PERMISSION_DENIED") {
            RecordingError.MIC_PERMISSION_DENIED
        } else {
            RecordingError.FOREGROUND_UNAVAILABLE
        }
        bus.complete(command.commandId, RecordingCommandResult(command.commandId, command.type, false,
            if (start) SessionStatus.IDLE else previousStatus, error))
        RecordingBridge.complete(command.commandId, code, message)
        if (start) stopSelf(startId)
    }

    /**
     * 仅在本次 RESUME 才把服务提升为麦克风前台、而续录未进入 RECORDING 时撤下通知。
     * 服务本身与旧会话（含读/录登记）保留，用户修正原因后可直接重试；普通录音暂停的常驻通知不受影响。
     */
    private fun withdrawPromotedResumeForeground(promoted: Boolean) {
        if (!promoted) return
        main.post {
            if (destroyed) return@post
            stopForeground(STOP_FOREGROUND_REMOVE)
            foregroundReady = false
        }
    }

    private fun execute(
        command: RecordingCommand,
        requestedSession: String?,
        requestedOnlyRecording: Boolean,
        startId: Int,
        promotedForResume: Boolean = false,
    ) {
        val rejectedStart = command.type == RecordingCommandType.START && controller.status != SessionStatus.IDLE
        // 旧会话首次 RESUME 才加载引擎/建管线；其失败必须保持可续录暂停，不能判成录音失败。
        val lazyResume = command.type == RecordingCommandType.RESUME && pipeline == null
        try {
            if (!rejectedStart) {
                errorCode = null
                errorMessage = null
            }
            if (command.type == RecordingCommandType.START) {
                check(controller.status == SessionStatus.IDLE) { "已有会话，请先停止当前录音" }
                check(!requestedSession.isNullOrBlank()) { "缺少会话身份" }
                sessions = FileSessionStore(File(root, "sessions.json"))
                chunks = FileChunkRepository(File(root, "chunks.json"))
                val sid = requestedSession
                check(sessions.find(sid) == null) { "会话身份已存在，禁止覆写" }
                // 与删除/导出共用同一进程内闸门；录音期间同一会话不得被删除或导出。
                SessionAccess.beginRecording(sid)
                val now = System.currentTimeMillis()
                createAsrRuntime(sid, requestedOnlyRecording, 0L)
                val binding = asrBinding
                sessions.create(RecordingSession(sid, SessionStatus.IDLE, DispatchState.BLOCKED, now,
                    binding?.model?.modelId, binding?.model?.modelVersion, binding?.model?.installationId,
                    SessionConfigHash.of(binding?.model, binding?.config), 0,
                    ClockAnchor(sid, now, System.nanoTime(), ClockQuality.DEVICE_BOOT_BASED)))
                sessionId = sid
                capturedMs = 0L
                capturedBaseMs = 0L
                reopenAsrStartSeq = 0L
                reopenExpectedModelId = null
                reopenExpectedModelVersion = null
                reopenExpectedConfigHash = null
                onlyRecording = requestedOnlyRecording
            }
            val result = controller.handle(command)
            if (!result.accepted) {
                errorCode = result.error?.name ?: "PIPELINE_UNAVAILABLE"
                errorMessage = when (result.error) {
                    RecordingError.MIC_PERMISSION_DENIED -> "请授予麦克风权限后重试"
                    RecordingError.FOREGROUND_UNAVAILABLE -> "请从可见页面启动录音"
                    RecordingError.ILLEGAL_STATE -> "当前状态不允许该操作"
                    else -> "录音管线不可用，请检查麦克风和存储空间"
                }
                if (command.type == RecordingCommandType.START) throw IllegalStateException(errorMessage)
            }
            persist()
            if (result.accepted && result.status == SessionStatus.IDLE) {
                clearSessionAccess()
                onlyRecording = true
            }
            // 录音登记必须保留以阻止删除；暂停态只放开同一会话已封存块的播放读取。
            if (result.accepted) {
                sessionId?.let { SessionAccess.setRecordingPaused(it, controller.status == SessionStatus.PAUSED) }
            }
            publish()
            bus.complete(command.commandId, result)
            RecordingBridge.complete(command.commandId, errorCode, errorMessage)
            main.post {
                when {
                    result.status == SessionStatus.IDLE -> {
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        foregroundReady = false
                        stopSelf(startId)
                    }
                    // 本次首续录才提升的前台，若仍停留在 PAUSED（权限被撤等）就撤下通知；
                    // 普通录音暂停（进入前已在后台）保留通知，由 resume 失败后的重试继续使用。
                    result.status == SessionStatus.PAUSED && promotedForResume -> {
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        foregroundReady = false
                    }
                    else -> updateNotification()
                }
            }
        } catch (error: Exception) {
            if (rejectedStart) {
                RecordingBridge.complete(command.commandId, "ILLEGAL_STATE", error.message)
            } else {
                if (command.type == RecordingCommandType.START && (pipeline?.capturedMs ?: 0L) == 0L) {
                    try { pipeline?.stopAndRelease() } catch (cleanup: Exception) { error.addSuppressed(cleanup) }
                    pipeline = null
                    releaseAsrBinding(error)
                    controller.reportStartupFailure()
                    try { persist() } catch (persistError: Exception) { error.addSuppressed(persistError) }
                    (sessionId ?: requestedSession)?.let { SessionAccess.endRecording(it) }
                    clearSessionAccess()
                    capturedMs = 0L
                    onlyRecording = true
                    errorCode = "PIPELINE_UNAVAILABLE"
                    errorMessage = error.message ?: "录音服务启动失败"
                    publish()
                } else if (lazyResume) {
                    try { releaseAsrBinding(error) } catch (cleanup: Exception) { error.addSuppressed(cleanup) }
                    sessionId?.let { sid ->
                        SessionAccess.endRecording(sid)
                        // 继续保留可续录暂停：恢复读租约，仍阻止删除并允许回听。
                        try { openLease = SessionAccess.beginRead(sid) } catch (_: Exception) { openLease = null }
                    }
                    controller.restorePausedAfterResumeFailure()
                    errorCode = (error as? RecordingStorageException)?.code ?: "PIPELINE_UNAVAILABLE"
                    errorMessage = error.message ?: "无法继续录音，请选择原会话所需模型或稍后重试"
                    // 不 persist：磁盘保持打开时的原状态，崩溃对账不会把可续录会话标成中断录音。
                    publish()
                    // 续录失败仍停在 PAUSED：撤下本次首续录才提升的前台通知，会话与服务保留以便重试。
                    withdrawPromotedResumeForeground(promotedForResume && controller.status == SessionStatus.PAUSED)
                } else fail(error)
                RecordingBridge.complete(command.commandId, errorCode, errorMessage)
            }
            bus.complete(command.commandId, RecordingCommandResult(command.commandId, command.type,
                false, controller.status, if (rejectedStart) RecordingError.ILLEGAL_STATE else RecordingError.PIPELINE_UNAVAILABLE))
            if (sessionId == null) main.post {
                stopForeground(STOP_FOREGROUND_REMOVE)
                foregroundReady = false
                stopSelf(startId)
            }
        }
    }

    /**
     * 把已保存会话绑定为可续录暂停：校验索引与块状态、登记录音闸门、固定原模型/模式，
     * 只建立 ASR 运行时而不打开麦克风；真正 RESUME 时才创建采集管线。
     *
     * 故意不 `persist()`：打开但未真正续录时磁盘保留原 IDLE，避免进程崩溃后被对账误判为中断录音。
     */
    private fun openExisting(
        command: RecordingCommand,
        requestedSession: String?,
        asrStartSeq: Long,
        startId: Int,
    ) {
        try {
            check(controller.status == SessionStatus.IDLE) { "已有录音会话，请先结束当前会话" }
            val sid = checkNotNull(requestedSession?.takeIf { it.isNotBlank() }) { "缺少会话身份" }
            sessions = FileSessionStore(File(root, "sessions.json"))
            chunks = FileChunkRepository(File(root, "chunks.json"))
            val existing = sessions.find(sid)
                ?: throw RecordingStorageException("SESSION_NOT_FOUND", "未知录音会话：$sid")
            require(existing.status == SessionStatus.IDLE) {
                "该会话状态为 ${existing.status.name}，需要恢复后才能继续"
            }
            require(chunks.findActive(sid) == null) { "会话还有未封存音频块，需要恢复检查" }
            // 打开但未续录只占读租约：阻止删除，同时允许回听/波形读取；RESUME 时再升级为录音租约。
            openLease = SessionAccess.beginRead(sid)
            sessionId = sid
            capturedBaseMs = chunks.listBySession(sid).mapNotNull { it.capturedEndMs }.maxOrNull() ?: 0L
            capturedMs = capturedBaseMs
            onlyRecording = existing.modelId == null
            reopenAsrStartSeq = asrStartSeq
            reopenExpectedModelId = existing.modelId
            reopenExpectedModelVersion = existing.modelVersion
            reopenExpectedConfigHash = existing.asrConfigHash
            // 历史选择不依赖活动 ASR 引擎：只恢复基础状态与字稿；引擎到 RESUME 才按原 profile 准备。
            val result = controller.handle(command)
            check(result.accepted) { "当前状态不允许打开录音" }
            errorCode = null
            errorMessage = null
            publish()
            bus.complete(command.commandId, result)
            RecordingBridge.complete(command.commandId, null, null)
        } catch (error: Exception) {
            try { releaseAsrBinding(error) } catch (cleanup: Exception) { error.addSuppressed(cleanup) }
            openLease?.close()
            openLease = null
            sessionId?.let { SessionAccess.endRecording(it) }
            sessionId = null
            capturedMs = 0L
            capturedBaseMs = 0L
            reopenAsrStartSeq = 0L
            reopenExpectedModelId = null
            reopenExpectedModelVersion = null
            reopenExpectedConfigHash = null
            onlyRecording = true
            if (controller.status != SessionStatus.IDLE) controller.reportStartupFailure()
            val code = (error as? RecordingStorageException)?.code ?: "PIPELINE_UNAVAILABLE"
            errorCode = code
            errorMessage = error.message ?: "打开录音失败"
            publish()
            RecordingBridge.complete(command.commandId, code, errorMessage)
            bus.complete(command.commandId, RecordingCommandResult(command.commandId, command.type,
                false, controller.status, RecordingError.ILLEGAL_STATE))
            main.post { if (sessionId == null) stopSelf(startId) }
        }
    }

    /**
     * 固定会话 ASR 运行时；[startSeq] 让续录从已有事件尾部继续，绝不重复 finalId。
     * 仅录音会话返回 null，不创建虚假识别生产者。
     */
    private fun createAsrRuntime(sid: String, onlyRecording: Boolean, startSeq: Long): SessionAsrEventPublisher? {
        if (onlyRecording) return null
        SessionAsrRegistry.events.requireReadyForSession()
        var publisher: SessionAsrEventPublisher? = null
        val binding = SessionAsrRegistry.requireFactory().create(
            sessionId = sid,
            onPcmFrame = { publisher?.onPcmFrame(it) ?: error("ASR事件发布器尚未就绪") },
            onFinalText = { publisher?.final(it) ?: error("ASR事件发布器尚未就绪") },
            onPartialText = { publisher?.partial(it) ?: error("ASR事件发布器尚未就绪") },
            onFailure = ::handleAsrFailure,
        )
        asrBinding = binding
        return SessionAsrEventPublisher(sid, binding.model,
            chunksFor = { start, end -> chunks.listBySession(sid).filter { chunk ->
                when (chunk.state) {
                    ChunkState.PLACEHOLDER, ChunkState.OPEN, ChunkState.SEALING -> true
                    else -> {
                        val chunkStart = chunk.capturedStartMs
                        val chunkEnd = chunk.capturedEndMs
                        chunkStart != null && chunkEnd != null && chunkStart <= end && chunkEnd >= start
                    }
                }
            } },
            offer = SessionAsrRegistry.events::offer,
            startSeq = startSeq,
        ).also { publisher = it }
    }

    private fun fail(error: Exception) {
        errorCode = (error as? RecordingStorageException)?.code
            ?: (error.cause as? RecordingStorageException)?.code
            ?: (error as? RecordingPipelineException)?.failure?.error?.name ?: "PIPELINE_UNAVAILABLE"
        errorMessage = error.message ?: "录音失败，已保留文件，请检查麦克风或存储"
        controller.reportFailure()
        // 失败不再属于“已暂停可播放”状态，回收暂停标记；录音登记仍保留以阻止删除。
        sessionId?.let { SessionAccess.setRecordingPaused(it, false) }
        try { pipeline?.pause() } catch (pauseError: Exception) { error.addSuppressed(pauseError) }
        try { persist() } catch (persistError: Exception) {
            errorMessage = "$errorMessage；保存会话状态失败：${persistError.message}"
        }
        publish()
        main.post { updateNotification() }
    }

    private fun handleAsrFailure(error: com.echofold.core.asr.engine.AsrEngineException) {
        if (!worker.isShutdown) try {
            worker.execute { if (sessionId != null && asrBinding != null && controller.status != SessionStatus.FAILED) fail(error) }
        } catch (_: java.util.concurrent.RejectedExecutionException) { }
    }

    private fun persist() {
        val sid = sessionId ?: return
        if (::sessions.isInitialized) sessions.updateState(sid, controller.status, controller.dispatchState)
    }

    /** 释放录音闸门登记；只清除当前会话，不触碰其他会话的读租约。 */
    private fun clearSessionAccess() {
        val current = sessionId ?: return
        sessionId = null
        openLease?.close()
        openLease = null
        reopenAsrStartSeq = 0L
        reopenExpectedModelId = null
        reopenExpectedModelVersion = null
        reopenExpectedConfigHash = null
        SessionAccess.endRecording(current)
    }

    private fun publish() {
        foregroundSession = ForegroundSession(sessionId, controller.status)
        RecordingBridge.publish(sessionId, controller.status.name,
            controller.status != SessionStatus.RECORDING || controller.dispatchState == DispatchState.BLOCKED,
            capturedMs, onlyRecording, errorCode, errorMessage)
    }

    private fun releaseAsrBinding(previous: Exception? = null) {
        val binding = asrBinding ?: return
        // 先移交所有权，close/release 抛错或重复清理也不能再次释放租约。
        asrBinding = null
        var failure = previous
        try { binding.sink.close() } catch (error: Exception) {
            if (failure == null) failure = error else failure.addSuppressed(error)
        }
        try { binding.release() } catch (error: Exception) {
            if (failure == null) failure = error else failure.addSuppressed(error)
        }
        if (previous == null) failure?.let { throw it }
    }

    private inner class Environment : RecordingEnvironment {
        override fun hasMicrophonePermission() = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        override fun canStartForeground() = foregroundReady
        override fun acquirePipeline(): Boolean {
            val sid = checkNotNull(sessionId)
            val sink = RecordingChunkSink(sid, root, chunks, AndroidAacChunkEncoderFactory(), { chunk ->
                sessions.updateActiveChunk(sid, chunk.chunkSeq)
            }, baseCapturedMs = capturedBaseMs)
            val created = DefaultRecordingPipelineFactory({ CaptureLanes(asrBinding?.sink, sink,
                AmplitudeSampler(listener = { RecordingBridge.offerAmplitude(sid, it) })) },
                audioConfig = com.echofold.capture.source.AudioRecordConfig(readBufferFrames = 96_000),
                baseCapturedMs = capturedBaseMs).create(sid)
            pipeline = created
            created.setStateListener { _, failure -> if (!worker.isShutdown) worker.execute {
                fail(failure?.cause as? Exception ?: if (failure != null)
                    RecordingPipelineException(failure.message, failure)
                    else RecordingStorageException("PCM_BACKPRESSURE", "音频保存队列已满，已停止采集，请检查存储"))
            } }
            try { created.start() } catch (error: Exception) {
                try { created.stopAndRelease() } catch (cleanup: Exception) { error.addSuppressed(cleanup) }
                pipeline = null
                releaseAsrBinding(error)
                throw error
            }
            return true
        }
        override fun pausePipeline() { checkNotNull(pipeline).pause(); capturedMs = checkNotNull(pipeline).capturedMs }
        override fun resumePipeline() {
            // 续录一开始就必须取消暂停标记：此后新块正在追加，同一会话不得再被当成“可播放暂停”。
            // 打开旧会话只绑定身份、不占麦克风、不加载引擎；第一次 RESUME 才按原 profile 创建。
            val sid = checkNotNull(sessionId)
            SessionAccess.setRecordingPaused(sid, false)
            val current = pipeline
            if (current != null) {
                current.resume()
                return
            }
            // 从“打开暂停”升级为真正录音：先释放读租约再登记录音租约。
            openLease?.close()
            openLease = null
            SessionAccess.beginRecording(sid)
            if (!onlyRecording && asrBinding == null) {
                val expectedId = reopenExpectedModelId
                val expectedVersion = reopenExpectedModelVersion
                val expectedConfig = reopenExpectedConfigHash
                createAsrRuntime(checkNotNull(sessionId), false, reopenAsrStartSeq)
                val binding = checkNotNull(asrBinding)
                val model = binding.model
                val compatible = expectedId == null ||
                    (model.modelId == expectedId &&
                        model.modelVersion == expectedVersion &&
                        (expectedConfig == null || SessionConfigHash.of(model, binding.config) == expectedConfig))
                if (!compatible) {
                    releaseAsrBinding()
                    throw RecordingStorageException("MODEL_INCOMPATIBLE",
                        "当前选中的模型或配置与原会话不一致，无法继续该转写会话")
                }
            }
            check(acquirePipeline()) { "无法恢复采集管线" }
        }
        override fun releasePipeline() {
            val current = pipeline
            try {
                if (current != null) {
                    if (controller.status == SessionStatus.STOPPING) publish()
                    current.stopAndRelease()
                }
            } finally {
                if (current != null) capturedMs = current.capturedMs
                pipeline = null
                releaseAsrBinding()
            }
        }
    }

    override fun onDestroy() {
        destroyed = true
        foregroundReady = false
        main.removeCallbacks(delivery)
        worker.execute {
            try { controller.release(); persist() }
            catch (error: Exception) { fail(error) }
            finally {
                try { releaseAsrBinding() } catch (error: Exception) { fail(error) }
                if (controller.status == SessionStatus.IDLE) {
                    clearSessionAccess()
                    onlyRecording = true
                }
                publish()
            }
        }
        worker.shutdown()
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun updateNotification() {
        if (!foregroundReady || destroyed) return
        val text = when (RecordingBridge.snapshot["status"]) {
            "RECORDING" -> if (onlyRecording) "正在录音" else "正在录音并实时转写"
            "PAUSED" -> if (onlyRecording) "录音已暂停" else "录音与实时转写已暂停"
            "FAILED" -> "录音保存异常，文件已保留，请打开查看"
            else -> "录音状态已更新"
        }
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(text))
    }

    private fun notification(text: String): Notification = Notification.Builder(this, CHANNEL_ID)
        .setSmallIcon(android.R.drawable.ic_btn_speak_now).setContentTitle("EchoFold 录音")
        .setContentText(text).setOngoing(true).setOnlyAlertOnce(true).setCategory(Notification.CATEGORY_SERVICE)
        .apply { packageManager.getLaunchIntentForPackage(packageName)?.let { launch ->
            setContentIntent(PendingIntent.getActivity(this@RecordingForegroundService, 0, launch,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        } }.build()

    companion object {
        const val ACTION_COMMAND = "com.echofold.capture.action.RECORDING_COMMAND"
        const val EXTRA_COMMAND_ID = "com.echofold.capture.extra.COMMAND_ID"
        const val EXTRA_COMMAND_TYPE = "com.echofold.capture.extra.COMMAND_TYPE"
        const val EXTRA_SESSION_ID = "com.echofold.capture.extra.SESSION_ID"
        const val EXTRA_ONLY_RECORDING = "com.echofold.capture.extra.ONLY_RECORDING"
        const val EXTRA_ASR_START_SEQ = "com.echofold.capture.extra.ASR_START_SEQ"
        private const val NOTIFICATION_ID = 4711
        private const val CHANNEL_ID = "echofold.recording"
        fun commandIntent(context: Context, commandId: String, type: RecordingCommandType,
            sessionId: String? = null, onlyRecording: Boolean = true): Intent =
            Intent(context, RecordingForegroundService::class.java).setAction(ACTION_COMMAND)
                .putExtra(EXTRA_COMMAND_ID, commandId).putExtra(EXTRA_COMMAND_TYPE, type.name)
                .putExtra(EXTRA_SESSION_ID, sessionId).putExtra(EXTRA_ONLY_RECORDING, onlyRecording)

        /** 打开已保存会话为可续录暂停；[asrStartSeq] 让新事件从已有尾部继续。 */
        fun reopenIntent(context: Context, commandId: String, sessionId: String, asrStartSeq: Long): Intent =
            Intent(context, RecordingForegroundService::class.java).setAction(ACTION_COMMAND)
                .putExtra(EXTRA_COMMAND_ID, commandId).putExtra(EXTRA_COMMAND_TYPE, RecordingCommandType.OPEN.name)
                .putExtra(EXTRA_SESSION_ID, sessionId).putExtra(EXTRA_ASR_START_SEQ, asrStartSeq)
    }
}
