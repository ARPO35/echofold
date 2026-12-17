package com.echofold.app.playback

import kotlin.math.floor

/**
 * 有界 PCM 窗口内的带符号分数步长采样器：线性插值、正反步长；
 * 越界时钳在首/尾帧并输出静音，反向步长立即恢复。
 */
internal class ScratchPcmSampler(
    private var samples: ShortArray,
    private val channels: Int,
    val sampleRate: Int,
    startFrame: Double,
) {
    init {
        require(channels > 0) { "channels 必须为正数" }
        require(sampleRate > 0) { "sampleRate 必须为正数" }
    }

    private val frameCount: Int get() = samples.size / channels
    private val lastFrame: Double get() = (frameCount - 1).coerceAtLeast(0).toDouble()
    private var cursor: Double = startFrame.coerceIn(0.0, lastFrame)
    private var blockedForward = false
    private var blockedBackward = false

    var atBoundary: Boolean = false
        private set

    fun positionFrames(): Double = cursor

    fun rebind(newSamples: ShortArray, cursorFrames: Double) {
        samples = newSamples
        cursor = cursorFrames.coerceIn(0.0, lastFrame)
        blockedForward = false
        blockedBackward = false
        atBoundary = false
    }

    fun read(out: ShortArray, offsetFrames: Int, frames: Int, step: Double): Int {
        if (frames <= 0) return 0
        val start = offsetFrames * channels
        val needed = start + frames * channels
        require(needed <= out.size) { "输出缓冲不足：需要 $needed，实际 ${out.size}" }
        if (step == 0.0) {
            silence(out, start, needed)
            atBoundary = false
            return frames
        }
        if (frameCount == 0) {
            silence(out, start, needed)
            atBoundary = true
            return frames
        }
        var boundary = false
        if (step > 0.0) blockedBackward = false
        if (step < 0.0) blockedForward = false
        for (i in 0 until frames) {
            val destination = start + i * channels
            if ((blockedForward && step > 0.0) || (blockedBackward && step < 0.0)) {
                silence(out, destination, destination + channels)
                cursor = cursor.coerceIn(0.0, lastFrame)
                boundary = true
                continue
            }
            if (cursor < 0.0 || cursor > lastFrame) {
                silence(out, destination, destination + channels)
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

    private fun silence(out: ShortArray, from: Int, to: Int) {
        java.util.Arrays.fill(out, from, to, 0.toShort())
    }
}
