package com.echofold.capture.pcm

import com.echofold.core.asr.engine.PcmFrame
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.sqrt

/** 相对满量程（32768）的振幅窗口；monoNs 为窗口最后样本时间戳。 */
data class AmplitudeSample(
    val monoNs: Long,
    val capturedStartMs: Long,
    val capturedEndMs: Long,
    val rms: Double,
    val peak: Double,
    val frames: Int,
)

/** 从真实 PCM 按固定窗口计算 RMS/peak；暂停丢弃未满窗口，避免拼出假窗口。 */
class AmplitudeSampler(
    private val windowFrames: Int = DEFAULT_WINDOW_FRAMES,
    private val listener: ((AmplitudeSample) -> Unit)? = null,
) : AmplitudeSink {
    init {
        require(windowFrames > 0) { "窗口帧数必须为正数：$windowFrames" }
    }

    private var paused: Boolean = false
    private var windowSampleCount: Int = 0
    private var sumSquares: Double = 0.0
    private var maxAbs: Int = 0
    private var windowStartCapturedMs: Long = 0L

    var sampleCount: Long = 0L
        private set
    val isPaused: Boolean get() = paused

    override fun accept(frame: PcmFrame) {
        append(
            samples = frame.samples,
            offset = frame.offset,
            length = frame.length,
            sampleRate = frame.sampleRate,
            monoNs = frame.monoNs,
            capturedStartMs = frame.capturedStartMs,
        )
    }

    fun append(
        samples: ShortArray,
        offset: Int,
        length: Int,
        sampleRate: Int,
        monoNs: Long,
        capturedStartMs: Long,
    ): List<AmplitudeSample> {
        require(offset >= 0 && length >= 0 && offset + length <= samples.size) {
            "非法的 PCM 视图：offset=$offset length=$length samples=${samples.size}"
        }
        require(sampleRate > 0) { "sampleRate 必须为正数：$sampleRate" }
        if (paused || length == 0) return emptyList()

        val produced = ArrayList<AmplitudeSample>(length / windowFrames + 1)
        var consumed = 0
        while (consumed < length) {
            val take = minOf(windowFrames - windowSampleCount, length - consumed)
            if (windowSampleCount == 0) {
                windowStartCapturedMs = capturedStartMs + consumed * 1_000L / sampleRate
            }
            val start = offset + consumed
            for (index in start until start + take) {
                val value = samples[index].toInt()
                sumSquares += value.toDouble() * value
                maxAbs = max(maxAbs, abs(value))
            }
            windowSampleCount += take
            consumed += take

            if (windowSampleCount == windowFrames) {
                produced += AmplitudeSample(
                    monoNs = monoNs + consumed * NANOS_PER_SECOND / sampleRate,
                    capturedStartMs = windowStartCapturedMs,
                    capturedEndMs = capturedStartMs + consumed * 1_000L / sampleRate,
                    rms = normalize(sqrt(sumSquares / windowFrames)),
                    peak = normalize(maxAbs.toDouble()),
                    frames = windowFrames,
                )
                sampleCount++
                resetWindow()
            }
        }
        listener?.let { callback -> produced.forEach(callback) }
        return produced
    }

    fun pause() {
        paused = true
        resetWindow()
    }

    fun resume() {
        paused = false
        resetWindow()
    }

    private fun resetWindow() {
        windowSampleCount = 0
        sumSquares = 0.0
        maxAbs = 0
    }

    private fun normalize(value: Double): Double = (value / FULL_SCALE).coerceIn(0.0, 1.0)

    companion object {
        const val DEFAULT_WINDOW_FRAMES: Int = 1_024
        private const val NANOS_PER_SECOND: Long = 1_000_000_000L
        private const val FULL_SCALE: Double = 32_768.0
    }
}
