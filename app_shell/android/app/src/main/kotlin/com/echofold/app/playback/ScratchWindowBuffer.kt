package com.echofold.app.playback

import android.util.Log

/**
 * 有界、可双向滚动的 PCM 窗口：按绝对帧索引拼接相邻块，解码在锁外，
 * 到达真实缺口/结尾后对应方向标记耗尽，反向可恢复。
 */
internal class ScratchWindowBuffer(
    private val segments: List<ScratchSegment>,
    private val decode: (List<ScratchSegment>, Long, Long) -> PcmWindowDecoder.Window =
        { segs, from, to -> PcmWindowDecoder().decodeSpan(segs, from, to) },
) {
    companion object {
        const val PREFETCH_AHEAD_MS = 1_500L
        const val PREFETCH_BACK_MS = 1_000L
        const val CHUNK_MS = 1_500L
        const val OVERLAP_MS = 250L
        const val MAX_COVERAGE_MS = 24_000L
        /** 偶发空解码不能永久判定为真实端点。 */
        private const val EMPTY_DECODE_RETRIES = 3
    }

    data class View(
        val samples: ShortArray,
        val startFrame: Long,
        val endFrame: Long,
        val sampleRate: Int,
        val channels: Int,
        val canForward: Boolean,
        val canBackward: Boolean,
    )

    private data class Plan(val forward: Boolean, val fromMs: Long, val toMs: Long)

    private val lock = Any()
    private var samples = ShortArray(0)
    private var startFrame = 0L
    private var sampleRate = 0
    private var channels = 0
    private var forwardExhausted = false
    private var backwardExhausted = false
    private var forwardEmptyStreak = 0
    private var backwardEmptyStreak = 0
    private val frameCount: Int get() = if (channels <= 0) 0 else samples.size / channels

    fun prime(centerMs: Long, backMs: Long = 3_000, aheadMs: Long = 6_000): Boolean = synchronized(lock) {
        val firstStart = segments.minOfOrNull { it.sessionStartMs } ?: centerMs
        val from = (centerMs - backMs).coerceAtLeast(firstStart)
        val window = decode(segments, from, centerMs + aheadMs)
        if (window.sampleRate <= 0 || window.samples.isEmpty()) return false
        samples = window.samples
        sampleRate = window.sampleRate
        channels = window.channels
        startFrame = frameAtMs(window.startMs)
        forwardExhausted = false
        backwardExhausted = false
        true
    }

    fun coverageStartMs(): Long = synchronized(lock) { if (sampleRate <= 0) 0L else msAtFrame(startFrame) }

    fun coverageEndMs(): Long = synchronized(lock) {
        if (sampleRate <= 0) 0L else msAtFrame(startFrame + frameCount)
    }

    fun view(): View = synchronized(lock) {
        View(
            samples = samples,
            startFrame = startFrame,
            endFrame = startFrame + frameCount,
            sampleRate = sampleRate,
            channels = channels,
            canForward = mayForward(),
            canBackward = mayBackward(),
        )
    }

    fun ensure(centerMs: Long, maxExtensions: Int = 4) {
        repeat(maxExtensions) {
            val plan = synchronized(lock) { planExtension(centerMs) }
            if (plan == null) {
                synchronized(lock) { trim(centerMs) }
                return
            }
            val window = try {
                decode(segments, plan.fromMs, plan.toMs)
            } catch (e: InterruptedException) {
                throw e
            } catch (_: Throwable) {
                null
            }
            if (window == null) return
            synchronized(lock) { applyDecoded(plan, window) }
        }
        synchronized(lock) { trim(centerMs) }
    }

    private fun applyDecoded(plan: Plan, window: PcmWindowDecoder.Window) {
        if (window.samples.isEmpty()) {
            val streak = if (plan.forward) ++forwardEmptyStreak else ++backwardEmptyStreak
            if (streak >= EMPTY_DECODE_RETRIES) markExhausted(plan.forward, "连续空解码")
            return
        }
        if (window.sampleRate != sampleRate || window.channels != channels) {
            markExhausted(plan.forward, "采样格式变化")
            return
        }
        val merged = if (plan.forward) mergeForward(window) else mergeBackward(window)
        if (merged) {
            if (plan.forward) forwardEmptyStreak = 0 else backwardEmptyStreak = 0
        } else {
            markExhausted(plan.forward, "窗口无法衔接")
        }
    }

    private fun markExhausted(forward: Boolean, reason: String) {
        if (forward) forwardExhausted = true else backwardExhausted = true
        val direction = if (forward) "前" else "后"
        runCatching {
            Log.w("EchoFold", "scratch 预取$direction 向到达真实端点（$reason）：${coverageStartMs()}–${coverageEndMs()} ms")
        }
    }

    private fun planExtension(centerMs: Long): Plan? {
        if (sampleRate <= 0 || frameCount == 0) return null
        val startMs = msAtFrame(startFrame)
        val endMs = msAtFrame(startFrame + frameCount)
        val deficitForward = (centerMs + PREFETCH_AHEAD_MS) - endMs
        val deficitBackward = startMs - (centerMs - PREFETCH_BACK_MS)
        val wantForward = deficitForward > 0 && mayForward()
        val wantBackward = deficitBackward > 0 && mayBackward()
        if (!wantForward && !wantBackward) return null
        return if (wantForward && (!wantBackward || deficitForward >= deficitBackward)) {
            val from = (endMs - OVERLAP_MS).coerceAtLeast(startMs)
            Plan(forward = true, fromMs = from, toMs = from + CHUNK_MS)
        } else {
            val to = (startMs + OVERLAP_MS).coerceAtMost(endMs)
            Plan(forward = false, fromMs = to - CHUNK_MS, toMs = to)
        }
    }

    private fun mayForward(): Boolean {
        if (forwardExhausted || sampleRate <= 0 || frameCount == 0) return false
        val endMs = msAtFrame(startFrame + frameCount)
        return segments.any { it.sessionStartMs <= endMs + 1 && it.sessionEndMs > endMs + 1 }
    }

    private fun mayBackward(): Boolean {
        if (backwardExhausted || sampleRate <= 0 || frameCount == 0) return false
        val startMs = msAtFrame(startFrame)
        return segments.any { it.sessionEndMs >= startMs - 1 && it.sessionStartMs < startMs - 1 }
    }

    private fun mergeForward(window: PcmWindowDecoder.Window): Boolean {
        val newStartAbs = frameAtMs(window.startMs)
        val oldEnd = startFrame + frameCount
        val newFrames = window.samples.size / channels
        if (newStartAbs > oldEnd + 1) return false
        val copyFrom = (oldEnd - newStartAbs).coerceIn(0L, newFrames.toLong()).toInt()
        if (copyFrom >= newFrames) return false
        val add = window.samples.copyOfRange(copyFrom * channels, newFrames * channels)
        val merged = ShortArray(samples.size + add.size)
        System.arraycopy(samples, 0, merged, 0, samples.size)
        System.arraycopy(add, 0, merged, samples.size, add.size)
        samples = merged
        return true
    }

    private fun mergeBackward(window: PcmWindowDecoder.Window): Boolean {
        val newStartAbs = frameAtMs(window.startMs)
        val newFrames = window.samples.size / channels
        val needed = startFrame - newStartAbs
        if (needed <= 0 || needed > newFrames) return false
        val keep = needed.toInt()
        val prefix = window.samples.copyOfRange(0, keep * channels)
        val merged = ShortArray(prefix.size + samples.size)
        System.arraycopy(prefix, 0, merged, 0, prefix.size)
        System.arraycopy(samples, 0, merged, prefix.size, samples.size)
        samples = merged
        startFrame = newStartAbs
        return true
    }

    private fun trim(centerMs: Long) {
        if (sampleRate <= 0) return
        val startMs = msAtFrame(startFrame)
        val endMs = msAtFrame(startFrame + frameCount)
        if (endMs - startMs <= MAX_COVERAGE_MS) return
        if (centerMs - startMs >= endMs - centerMs) {
            val keepFromMs = (centerMs - 6_000).coerceAtLeast(startMs)
            val dropFrames = (frameAtMs(keepFromMs) - startFrame).toInt().coerceIn(0, frameCount)
            if (dropFrames <= 0) return
            samples = samples.copyOfRange(dropFrames * channels, samples.size)
            startFrame += dropFrames
        } else {
            val keepToMs = (centerMs + 6_000).coerceAtMost(endMs)
            val keepFrames = (frameAtMs(keepToMs) - startFrame).toInt().coerceIn(0, frameCount)
            if (keepFrames >= frameCount) return
            samples = samples.copyOfRange(0, keepFrames * channels)
        }
    }

    private fun frameAtMs(ms: Long): Long =
        if (sampleRate <= 0) 0L else Math.round(ms.toDouble() * sampleRate / 1000.0)

    private fun msAtFrame(frame: Long): Long =
        if (sampleRate <= 0) 0L else Math.round(frame.toDouble() * 1000.0 / sampleRate)
}
