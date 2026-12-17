package com.echofold.capture.pipeline

import com.echofold.capture.pcm.AmplitudeSampler
import com.echofold.capture.pcm.AsrSink
import com.echofold.capture.pcm.DispatchResult
import com.echofold.capture.pcm.EncoderSink
import com.echofold.capture.pcm.LaneSubscription
import com.echofold.capture.pcm.LifecycleAsrSink
import com.echofold.capture.pcm.LifecycleEncoderSink
import com.echofold.capture.pcm.PcmDispatcher
import com.echofold.capture.source.AndroidAudioRecordFactory
import com.echofold.capture.source.AudioCaptureError
import com.echofold.capture.source.AudioRecordConfig
import com.echofold.capture.source.AudioRecordFactory
import com.echofold.capture.source.AudioRecordSource
import com.echofold.capture.source.CaptureFailure
import com.echofold.capture.source.FrameReadResult
import com.echofold.capture.source.SourceOpenResult
import com.echofold.core.model.DispatchState
import java.util.concurrent.locks.LockSupport

fun interface RecordingPipelineStateListener {
    fun onStateChanged(dispatch: DispatchState, failure: CaptureFailure?)
}

/** 一次录音会话的采集管线；接口与实现分离，便于服务用 fake 验证命令流。 */
interface RecordingPipeline {
    val capturedMs: Long get() = 0L
    fun start()
    fun pause()
    fun resume()
    fun stopAndRelease()
    fun setStateListener(listener: RecordingPipelineStateListener?) {}
}

class RecordingPipelineException(
    message: String,
    val failure: CaptureFailure,
    cause: Throwable? = null,
) : Exception(message, cause)

fun interface RecordingPipelineFactory {
    fun create(sessionId: String): RecordingPipeline?
}

/** 三条车道的消费者与容量（单位：帧，按 48kHz 估算）。 */
data class CaptureLanes(
    val asr: AsrSink?,
    val encoder: EncoderSink,
    val amplitude: AmplitudeSampler,
    val asrCapacityFrames: Int = DEFAULT_ASR_CAPACITY,
    val encoderCapacityFrames: Int = DEFAULT_ENCODER_CAPACITY,
    val amplitudeCapacityFrames: Int = DEFAULT_AMPLITUDE_CAPACITY,
    val readBufferFrames: Int = DEFAULT_READ_BUFFER_FRAMES,
) {
    init {
        require(asrCapacityFrames > 0) { "ASR 车道容量必须为正数：$asrCapacityFrames" }
        require(encoderCapacityFrames > 0) { "编码车道容量必须为正数：$encoderCapacityFrames" }
        require(amplitudeCapacityFrames > 0) { "振幅车道容量必须为正数：$amplitudeCapacityFrames" }
        require(readBufferFrames > 0) { "读取缓冲帧数必须为正数：$readBufferFrames" }
    }

    companion object {
        const val DEFAULT_ASR_CAPACITY: Int = 100
        const val DEFAULT_ENCODER_CAPACITY: Int = 200
        const val DEFAULT_AMPLITUDE_CAPACITY: Int = 4
        const val DEFAULT_READ_BUFFER_FRAMES: Int = 4_096
    }
}

/** 采集仅读取和入有界队列；ASR 与编码各自消费，暂停/停止先冻结读取再排空并封存。 */
class DefaultRecordingPipeline(
    private val sessionId: String,
    private val audioConfig: AudioRecordConfig,
    private val sourceFactory: AudioRecordFactory,
    private val lanes: CaptureLanes,
    private val baseCapturedMs: Long = 0L,
) : RecordingPipeline {
    private val readLock = Any()
    private val encoderControl = Any()
    @Volatile private var running = false
    @Volatile private var paused = false
    @Volatile private var failure: Throwable? = null
    @Volatile private var listener: RecordingPipelineStateListener? = null
    @Volatile private var acceptedFrames = 0L
    @Volatile private var rotationPending = false
    private var samplesUntilBoundary = Long.MAX_VALUE
    private var source: AudioRecordSource? = null
    private var dispatcher: PcmDispatcher? = null
    private var captureThread: Thread? = null
    private val consumers = ArrayList<Thread>(2)
    private val buffer = ShortArray(lanes.readBufferFrames)
    private val lifecycle get() = lanes.encoder as? LifecycleEncoderSink
    private val lifecycleAsr = lanes.asr as? LifecycleAsrSink
    private var actualSampleRate = audioConfig.primarySampleRate

    override val capturedMs: Long
        get() = baseCapturedMs + acceptedFrames * 1000L / (source?.sampleRate ?: actualSampleRate)

    override fun setStateListener(listener: RecordingPipelineStateListener?) {
        this.listener = listener
    }

    override fun start() {
        check(source == null) { "采集管线已打开" }
        val capture = AudioRecordSource(sourceFactory, audioConfig, baseCapturedMs = baseCapturedMs)
        source = capture
        when (val opened = capture.open()) {
            is SourceOpenResult.Failed -> throw RecordingPipelineException(opened.failure.message, opened.failure)
            is SourceOpenResult.Opened -> {
                actualSampleRate = opened.sampleRate
                lifecycle?.start(opened.sampleRate)
            }
        }
        samplesUntilBoundary = lifecycle?.framesUntilBoundary ?: Long.MAX_VALUE
        val subscriptions = buildList {
            lanes.asr?.let { add(LaneSubscription("asr", lanes.asrCapacityFrames, it)) }
            add(LaneSubscription("encoder", lanes.encoderCapacityFrames, lanes.encoder))
            add(LaneSubscription("amplitude", lanes.amplitudeCapacityFrames, lanes.amplitude))
        }
        dispatcher = PcmDispatcher(sessionId, capture.sampleRate, subscriptions)
        running = true
        lanes.asr?.let { consumers += daemon("echofold-asr") { drainLoop("asr") } }
        consumers += daemon("echofold-encoder") { drainLoop("encoder") }
        captureThread = daemon("echofold-capture") { captureLoop() }
    }

    /** 读取为非阻塞；锁只保护当前 read+submit，不等待消费/文件操作。 */
    private fun freeze() {
        synchronized(readLock) {
            paused = true
            source?.pause()
            lanes.amplitude.pause()
        }
    }

    private fun drainAccepted() {
        val dispatch = dispatcher ?: return
        while (true) {
            dispatch.lastConsumerFailure?.let { throw it }
            if (dispatch.totalDepth() == 0) return
            LockSupport.parkNanos(1_000_000L)
        }
    }

    override fun pause() {
        freeze()
        drainAccepted()
        try {
            lifecycleAsr?.finishSegment()
        } finally {
            synchronized(encoderControl) { lifecycle?.pause() }
        }
        // 读取/背压失败仍保存全部已接受 PCM，但命令不能冒充正常暂停。
        failure?.let { throw it }
    }

    override fun resume() {
        check(failure == null) { "采集已失败，请先停止并检查保存文件" }
        synchronized(encoderControl) { lifecycle?.resume() }
        samplesUntilBoundary = lifecycle?.framesUntilBoundary ?: Long.MAX_VALUE
        rotationPending = false
        synchronized(readLock) {
            source?.resume()
            source?.failureOrNull?.let { throw RecordingPipelineException(it.message, it) }
            lanes.amplitude.resume()
            paused = false
        }
    }

    override fun stopAndRelease() {
        try {
            freeze()
            drainAccepted()
            try {
                lifecycleAsr?.finishSegment()
            } finally {
                synchronized(encoderControl) { lifecycle?.stop() }
            }
            failure?.let { throw it }
        } finally {
            running = false
            captureThread?.join()
            consumers.forEach { it.join() }
            try {
                lifecycleAsr?.close()
            } finally {
                source?.close()
                source = null
            }
        }
    }

    private fun captureLoop() {
        while (running) {
            try {
                synchronized(readLock) {
                    if (!paused && failure == null && !rotationPending) {
                        val capture = checkNotNull(source)
                        val dispatch = checkNotNull(dispatcher)
                        if (!dispatch.hasCapacity()) throw com.echofold.capture.encoder.RecordingStorageException(
                            "PCM_BACKPRESSURE",
                            "音频队列达到硬上限，已停止麦克风；正在保存已接受的音频",
                        )
                        val length = minOf(buffer.size.toLong(), samplesUntilBoundary).toInt()
                        when (val result = capture.read(buffer, length = length)) {
                            is FrameReadResult.Read -> if (result.frames > 0) {
                                check(
                                    dispatch.submit(
                                        result.frameIndex,
                                        result.firstMonoNs,
                                        result.capturedStartMs,
                                        buffer,
                                        0,
                                        result.frames,
                                    ) is DispatchResult.Accepted,
                                ) { "PCM 队列已满，已停止采集，当前读取未提交" }
                                acceptedFrames += result.frames
                                samplesUntilBoundary -= result.frames
                                if (samplesUntilBoundary == 0L) rotationPending = true
                                dispatch.drain("amplitude")
                            }

                            is FrameReadResult.Failed ->
                                throw RecordingPipelineException(result.failure.message, result.failure)
                            else -> Unit
                        }
                    }
                }
            } catch (error: Throwable) {
                reportFailure(error)
            }
            LockSupport.parkNanos(1_000_000L)
        }
    }

    private fun drainLoop(laneId: String) {
        val dispatch = checkNotNull(dispatcher)
        while (running) {
            if (dispatch.lastConsumerFailure == null) {
                dispatch.drain(laneId, 8)
                dispatch.lastConsumerFailure?.let { reportFailure(it) }
                if (failure == null && laneId == "encoder" && rotationPending && dispatch.totalDepth() == 0 && !paused) {
                    try {
                        synchronized(encoderControl) {
                            if (!paused) {
                                lifecycle?.prepareNextChunk()
                                samplesUntilBoundary = lifecycle?.framesUntilBoundary ?: Long.MAX_VALUE
                                rotationPending = false
                            }
                        }
                    } catch (error: Throwable) {
                        reportFailure(error)
                    }
                }
            }
            LockSupport.parkNanos(1_000_000L)
        }
    }

    private fun reportFailure(error: Throwable) {
        synchronized(readLock) {
            if (failure != null) return
            failure = error
            source?.block()
            lanes.amplitude.pause()
        }
        listener?.onStateChanged(
            DispatchState.BLOCKED,
            (error as? RecordingPipelineException)?.failure
                ?: CaptureFailure(AudioCaptureError.READ_FAILED, error.message ?: "录音采集失败", error),
        )
    }

    private fun daemon(name: String, action: () -> Unit): Thread =
        Thread(action, name).apply {
            isDaemon = true
            start()
        }
}

/** 默认管线工厂：没有可用车道时返回 null，服务据此拒绝 START。 */
class DefaultRecordingPipelineFactory(
    private val lanesFactory: (sessionId: String) -> CaptureLanes,
    private val audioConfig: AudioRecordConfig = AudioRecordConfig(),
    private val sourceFactory: AudioRecordFactory = AndroidAudioRecordFactory(),
    private val baseCapturedMs: Long = 0L,
) : RecordingPipelineFactory {
    override fun create(sessionId: String): RecordingPipeline = DefaultRecordingPipeline(
        sessionId = sessionId,
        audioConfig = audioConfig,
        sourceFactory = sourceFactory,
        lanes = lanesFactory(sessionId),
        baseCapturedMs = baseCapturedMs,
    )
}
