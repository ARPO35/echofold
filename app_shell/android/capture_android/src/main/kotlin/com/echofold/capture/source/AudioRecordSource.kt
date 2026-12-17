package com.echofold.capture.source

/**
 * AudioRecord 采集封装：实际帧推进时间轴，暂停与 BLOCKED 都不推进；
 * 读取失败进入粘性 FAULTED，[close] 幂等。
 */
class AudioRecordSource(
    private val factory: AudioRecordFactory,
    private val config: AudioRecordConfig = AudioRecordConfig(),
    private val clock: MonotonicClock = MonotonicClock { System.nanoTime() },
    private val baseCapturedMs: Long = 0L,
) {
    private enum class State { NEW, RECORDING, PAUSED, BLOCKED, FAULTED, CLOSED }

    private var state: State = State.NEW
    private var handle: AudioRecordHandle? = null
    private var selectedSampleRate: Int = config.primarySampleRate
    private var lastTimestampMonoNs: Long? = null
    private var resumeStateAfterBlock: State = State.RECORDING
    private var lastFailure: CaptureFailure = CaptureFailure(AudioCaptureError.READ_FAILED, "采集器尚未打开")

    var capturedFrames: Long = 0L
        private set
    var frameIndex: Long = 0L
        private set
    var timestampDiscontinuityCount: Long = 0L
        private set

    val sampleRate: Int get() = selectedSampleRate
    val isOpen: Boolean get() = state != State.NEW && state != State.CLOSED
    val failureOrNull: CaptureFailure? get() = if (state == State.FAULTED) lastFailure else null

    fun open(): SourceOpenResult {
        when (state) {
            State.RECORDING, State.PAUSED, State.BLOCKED ->
                return SourceOpenResult.Opened(selectedSampleRate, config.channelCount)

            State.CLOSED -> return SourceOpenResult.Failed(
                CaptureFailure(AudioCaptureError.READ_FAILED, "采集器已关闭，不能重新打开"),
            )

            State.NEW -> Unit

            State.FAULTED -> {
                handle?.let { releaseQuietly(it) }
                handle = null
            }
        }

        val created = try {
            factory.create(config)
        } catch (error: RuntimeException) {
            when (error) {
                is SecurityException -> return permissionFailure(error)
                is UnsupportedOperationException, is IllegalArgumentException -> return unsupportedFailure(error)
                is IllegalStateException -> return SourceOpenResult.Failed(
                    CaptureFailure(AudioCaptureError.DEVICE_IN_USE, "麦克风被其他应用占用", error),
                )
                else -> return SourceOpenResult.Failed(
                    CaptureFailure(AudioCaptureError.READ_FAILED, "创建 AudioRecord 失败", error),
                )
            }
        }

        try {
            created.start()
        } catch (error: RuntimeException) {
            releaseQuietly(created)
            return SourceOpenResult.Failed(
                startFailure(error, "AudioRecord 启动失败：设备被占用", "AudioRecord 启动失败"),
            )
        }

        handle = created
        selectedSampleRate = created.sampleRate
        state = State.RECORDING
        lastTimestampMonoNs = null
        return SourceOpenResult.Opened(selectedSampleRate, created.channelCount)
    }

    fun read(
        destination: ShortArray,
        offset: Int = 0,
        length: Int = destination.size,
    ): FrameReadResult {
        require(offset >= 0 && length > 0 && offset + length <= destination.size) {
            "非法的读取视图：offset=$offset length=$length size=${destination.size}"
        }
        when (state) {
            State.NEW -> return FrameReadResult.NotOpened
            State.CLOSED -> return FrameReadResult.Failed(CaptureFailure(AudioCaptureError.READ_FAILED, "采集器已关闭"))
            State.PAUSED -> return FrameReadResult.Paused
            State.BLOCKED -> return FrameReadResult.Blocked
            State.FAULTED -> return FrameReadResult.Failed(lastFailure)
            State.RECORDING -> Unit
        }
        val active = handle ?: return FrameReadResult.Failed(
            CaptureFailure(AudioCaptureError.READ_FAILED, "采集句柄缺失"),
        )

        val readFrames = try {
            active.read(destination, offset, length)
        } catch (error: RuntimeException) {
            return fault(readFailure(error))
        }
        if (readFrames < 0) return fault(classifyReadError(readFrames))
        if (readFrames == 0) {
            // 非阻塞暂无数据：不推进 frameIndex/时间轴。
            return FrameReadResult.Read(
                frames = 0,
                frameIndex = frameIndex,
                firstMonoNs = lastTimestampMonoNs ?: clock.nanoTime(),
                capturedStartMs = capturedMillis(),
                timestampDiscontinuity = false,
            )
        }

        val capturedStartMs = capturedMillis()
        val deviceStamp = active.latestTimestampMonoNs()
        val firstMonoNs = deviceStamp ?: clock.nanoTime()
        val discontinuity = isDiscontinuity(deviceStamp, readFrames)
        if (discontinuity) timestampDiscontinuityCount++
        lastTimestampMonoNs = firstMonoNs
        capturedFrames += readFrames
        val index = frameIndex
        frameIndex++

        return FrameReadResult.Read(
            frames = readFrames,
            frameIndex = index,
            firstMonoNs = firstMonoNs,
            capturedStartMs = capturedStartMs,
            timestampDiscontinuity = discontinuity,
        )
    }

    fun pause() {
        if (state != State.RECORDING) return
        handle?.stop()
        state = State.PAUSED
    }

    fun resume() {
        if (state != State.PAUSED) return
        val active = handle ?: return
        if (!startOrFault(active, "恢复采集失败：设备不可用", "恢复采集失败")) return
        state = State.RECORDING
    }

    /** 保存保护门：停止读取新 PCM，但不释放句柄；恢复走 [unblock]。 */
    fun block() {
        when (state) {
            State.RECORDING -> {
                handle?.let { stopQuietly(it) }
                resumeStateAfterBlock = State.RECORDING
                state = State.BLOCKED
            }

            State.PAUSED -> {
                resumeStateAfterBlock = State.PAUSED
                state = State.BLOCKED
            }

            else -> Unit
        }
    }

    fun unblock() {
        if (state != State.BLOCKED) return
        if (resumeStateAfterBlock == State.PAUSED) {
            state = State.PAUSED
            return
        }
        val active = handle ?: run {
            state = State.FAULTED
            return
        }
        if (!startOrFault(active, "解除 BLOCKED 失败：设备不可用", "解除 BLOCKED 失败")) return
        state = State.RECORDING
    }

    fun close() {
        val active = handle
        if (state == State.CLOSED) return
        if (active != null) {
            stopQuietly(active)
            releaseQuietly(active)
        }
        handle = null
        state = State.CLOSED
    }

    private fun capturedMillis(): Long = baseCapturedMs + capturedFrames * 1_000L / selectedSampleRate

    /** 设备时间戳跨度超过音频应有跨度（4 倍 + 100ms）才标记断裂，不丢弃音频。 */
    private fun isDiscontinuity(deviceStamp: Long?, readFrames: Int): Boolean {
        if (deviceStamp == null) return false
        val previous = lastTimestampMonoNs ?: return false
        val audioSpanNs = readFrames * 1_000_000_000L / selectedSampleRate
        return deviceStamp - previous > audioSpanNs * 4 + DISCONTINUITY_SLACK_NS
    }

    private fun fault(failure: CaptureFailure): FrameReadResult {
        lastFailure = failure
        handle?.let { stopQuietly(it) }
        state = State.FAULTED
        return FrameReadResult.Failed(failure)
    }

    private fun startOrFault(active: AudioRecordHandle, deviceMessage: String, failureMessage: String): Boolean {
        return try {
            active.start()
            true
        } catch (error: RuntimeException) {
            fault(startFailure(error, deviceMessage, failureMessage))
            false
        }
    }

    private fun startFailure(error: RuntimeException, deviceMessage: String, failureMessage: String): CaptureFailure =
        when (error) {
            is SecurityException -> permissionFailure(error).failure
            is IllegalStateException -> CaptureFailure(AudioCaptureError.DEVICE_IN_USE, deviceMessage, error)
            else -> CaptureFailure(AudioCaptureError.READ_FAILED, failureMessage, error)
        }

    private fun readFailure(error: RuntimeException): CaptureFailure = when (error) {
        is SecurityException -> permissionFailure(error).failure
        is IllegalStateException -> CaptureFailure(AudioCaptureError.DEVICE_IN_USE, "AudioRecord 读取时设备不可用", error)
        else -> CaptureFailure(AudioCaptureError.READ_FAILED, "AudioRecord 读取失败", error)
    }

    private fun permissionFailure(error: Throwable): SourceOpenResult.Failed =
        SourceOpenResult.Failed(CaptureFailure(AudioCaptureError.MIC_PERMISSION_DENIED, "缺少麦克风权限", error))

    private fun unsupportedFailure(error: Throwable): SourceOpenResult.Failed =
        SourceOpenResult.Failed(
            CaptureFailure(
                AudioCaptureError.UNSUPPORTED_CONFIGURATION,
                "设备不支持候选采集配置：${config.preferredSampleRates}",
                error,
            ),
        )

    private fun classifyReadError(code: Int): CaptureFailure = when (code) {
        READ_ERROR_DEAD_OBJECT ->
            CaptureFailure(AudioCaptureError.DEVICE_IN_USE, "音频设备已断开或被占用（错误码 $code）")

        READ_ERROR_INVALID_OPERATION, READ_ERROR_BAD_VALUE ->
            CaptureFailure(AudioCaptureError.READ_FAILED, "AudioRecord 读取参数非法或状态错误（错误码 $code）")

        else -> CaptureFailure(AudioCaptureError.READ_FAILED, "AudioRecord 读取失败（错误码 $code）")
    }

    private fun stopQuietly(active: AudioRecordHandle) {
        try {
            active.stop()
        } catch (_: RuntimeException) {
        }
    }

    private fun releaseQuietly(active: AudioRecordHandle) {
        try {
            active.release()
        } catch (_: RuntimeException) {
        }
    }

    private companion object {
        const val READ_ERROR_INVALID_OPERATION: Int = -3
        const val READ_ERROR_BAD_VALUE: Int = -2
        const val READ_ERROR_DEAD_OBJECT: Int = -6
        const val DISCONTINUITY_SLACK_NS: Long = 100_000_000L
    }
}
