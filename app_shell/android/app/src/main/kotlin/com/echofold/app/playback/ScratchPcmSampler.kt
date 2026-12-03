package com.echofold.app.playback

import kotlin.math.floor

/**
 * 有界 PCM 窗口内的带符号分数步长采样器。
 *
 * [samples] 是 interleaved PCM16；游标以帧（含小数）为单位。每一输出帧按当前游标
 * 线性插值，正步长自然向前、负步长自然倒放；越界时钳在首/尾帧并输出静音，直到
 * 步长方向回转，避免在边界循环爆音。纯逻辑、无 Android 依赖，可直接 JVM 测试。
 */
internal class ScratchPcmSampler(
    private val samples: ShortArray,
    private val channels: Int,
    val sampleRate: Int,
    startFrame: Double,
) {
    init {
        require(channels > 0) { "channels 必须为正数" }
        require(sampleRate > 0) { "sampleRate 必须为正数" }
    }

    private val frameCount: Int = samples.size / channels
    val frameCountValue: Int
        get() = frameCount

    private val lastFrame: Double
        get() = (frameCount - 1).coerceAtLeast(0).toDouble()

    private var cursor: Double = startFrame.coerceIn(0.0, lastFrame)

    // 已采样过边界帧后，同向继续只输出静音；反向 step 立即从边界帧恢复。
    private var blockedForward = false
    private var blockedBackward = false

    /** 当前帧位置（含小数）。 */
    fun positionFrames(): Double = cursor

    fun positionMs(): Int =
        if (sampleRate <= 0) 0 else (cursor / sampleRate * 1000.0).toInt()

    fun seekToFrame(frame: Double) {
        cursor = frame.coerceIn(0.0, lastFrame)
        blockedForward = false
        blockedBackward = false
        atBoundary = false
    }

    /** 越界时游标钳在边界并持续输出静音。 */
    var atBoundary: Boolean = false
        private set

    /**
     * 填充 [frames] 帧。返回实际写入到 [out] 的帧数（始终等于请求帧数；边界处写静音）。
     * [step] 为每输出帧前进的源帧数，可负、可为小数。
     */
    fun read(out: ShortArray, offsetFrames: Int, frames: Int, step: Double): Int {
        if (frames <= 0) return 0
        val start = offsetFrames * channels
        val needed = start + frames * channels
        require(needed <= out.size) { "输出缓冲不足：需要 $needed，实际 ${out.size}" }
        if (step == 0.0) {
            // 停住/速率为 0 时必须静音，不能把同一采样反复写出形成直流嗡声。
            java.util.Arrays.fill(out, start, needed, 0.toShort())
            atBoundary = false
            return frames
        }
        if (frameCount == 0) {
            java.util.Arrays.fill(out, start, needed, 0.toShort())
            atBoundary = true
            return frames
        }
        var boundary = false
        // 反向（朝窗口内部）移动时解除对应边界的阻挡；同向持续则保持静音。
        if (step > 0.0) blockedBackward = false
        if (step < 0.0) blockedForward = false
        for (i in 0 until frames) {
            val destination = start + i * channels
            if ((blockedForward && step > 0.0) || (blockedBackward && step < 0.0)) {
                java.util.Arrays.fill(out, destination, destination + channels, 0.toShort())
                cursor = cursor.coerceIn(0.0, lastFrame)
                boundary = true
                continue
            }
            if (cursor < 0.0 || cursor > lastFrame) {
                // 越界只输出静音；游标保持在边界，方便反向立即恢复。
                java.util.Arrays.fill(out, destination, destination + channels, 0.toShort())
                cursor = cursor.coerceIn(0.0, lastFrame)
                if (step > 0.0) blockedForward = true
                if (step < 0.0) blockedBackward = true
                boundary = true
                continue
            }
            val index = floor(cursor)
            val fraction = cursor - index
            val first = index.toInt()
            val second = if (first + 1 < frameCount) first + 1 else first
            val firstBase = first * channels
            val secondBase = second * channels
            for (channel in 0 until channels) {
                val a = samples[firstBase + channel].toDouble()
                val b = samples[secondBase + channel].toDouble()
                out[destination + channel] = (a + (b - a) * fraction).toInt().toShort()
            }
            cursor += step
            if (cursor < 0.0) {
                cursor = 0.0
                blockedBackward = true
                boundary = true
            } else if (cursor > lastFrame) {
                cursor = lastFrame
                blockedForward = true
                boundary = true
            }
        }
        atBoundary = boundary
        return frames
    }
}