package com.echofold.capture.source

/** 采集采样率偏好：优先 48kHz，其次 44.1kHz，最后退回 16kHz；实际值由工厂探测。 */
data class AudioRecordConfig(
    val preferredSampleRates: List<Int> = listOf(48_000, 44_100, 16_000),
    val channelCount: Int = 1,
    val source: AudioSourceKind = AudioSourceKind.VOICE_RECOGNITION,
    /** 读取缓冲区帧数；null 表示由平台 `minBufferSize` 决定。 */
    val readBufferFrames: Int? = null,
) {
    init {
        require(preferredSampleRates.isNotEmpty()) { "至少需要一个采样率候选" }
        require(preferredSampleRates.all { it > 0 }) { "采样率必须为正数：$preferredSampleRates" }
        require(channelCount in 1..2) { "本阶段只支持 1 或 2 声道：$channelCount" }
        require(readBufferFrames == null || readBufferFrames > 0) {
            "readBufferFrames 必须为正数：$readBufferFrames"
        }
    }

    val primarySampleRate: Int get() = preferredSampleRates.first()
}

enum class AudioSourceKind { MIC, VOICE_RECOGNITION }

/** 采集错误分类；UI 与诊断据此给出可操作原因。 */
enum class AudioCaptureError {
    MIC_PERMISSION_DENIED,
    DEVICE_IN_USE,
    READ_FAILED,
    UNSUPPORTED_CONFIGURATION,
}

data class CaptureFailure(
    val error: AudioCaptureError,
    val message: String,
    val cause: Throwable? = null,
)

sealed interface SourceOpenResult {
    data class Opened(val sampleRate: Int, val channelCount: Int) : SourceOpenResult
    data class Failed(val failure: CaptureFailure) : SourceOpenResult
}

sealed interface FrameReadResult {
    /**
     * [frameIndex] 为会话内单调序号；[capturedStartMs] 为有效音频时间轴偏移（不含暂停间隙）；
     * [frames] 为 0 表示非阻塞暂无数据，调用方应退避而不是视为错误。
     */
    data class Read(
        val frames: Int,
        val frameIndex: Long,
        val firstMonoNs: Long,
        val capturedStartMs: Long,
        val timestampDiscontinuity: Boolean,
    ) : FrameReadResult

    data object Paused : FrameReadResult
    data object Blocked : FrameReadResult
    data object NotOpened : FrameReadResult
    data class Failed(val failure: CaptureFailure) : FrameReadResult
}

fun interface MonotonicClock {
    fun nanoTime(): Long
}

/** AudioRecord 句柄抽象；平台异常由 [AudioRecordSource] 统一分类。 */
interface AudioRecordHandle {
    val sampleRate: Int
    val channelCount: Int
    fun start()
    fun read(destination: ShortArray, offset: Int, length: Int): Int
    fun stop()
    fun release()
    fun latestTimestampMonoNs(): Long?
}

interface AudioRecordFactory {
    fun create(config: AudioRecordConfig): AudioRecordHandle
}
