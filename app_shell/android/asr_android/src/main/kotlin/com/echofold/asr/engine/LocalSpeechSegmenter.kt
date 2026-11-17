package com.echofold.asr.engine

import com.echofold.core.asr.engine.PcmFrame
import java.util.ArrayDeque

/** 连续样本坐标只用于索引；时间始终映射回输入帧，不将暂停或丢帧伪装为音频。 */
internal class LocalAudioTimeline {
    private data class Entry(val start: Long, val end: Long, val capturedMs: Long, val monoNs: Long)
    private val entries = ArrayDeque<Entry>()
    var samples: Long = 0
        private set

    fun add(frame: PcmFrame) {
        entries.addLast(Entry(samples, samples + frame.length, frame.capturedStartMs, frame.monoNs))
        samples += frame.length
    }

    fun time(sample: Long, end: Boolean = false): Pair<Long, Long> {
        val entry = entries.firstOrNull { sample >= it.start && (sample < it.end || end && sample == it.end) }
            ?: error("音频时间映射越界：$sample")
        val offset = sample - entry.start
        return Pair(entry.capturedMs + offset * 1000 / SAMPLE_RATE, entry.monoNs + offset * 1_000_000_000 / SAMPLE_RATE)
    }

    fun discardBefore(sample: Long) {
        while (entries.isNotEmpty() && entries.first.end <= sample) entries.removeFirst()
    }

    fun clear() { entries.clear() }
}

/** Silero 概率驱动停顿，应用自己的硬上限保证持续讲话也能出字。 */
internal class LocalSpeechSegmenter(
    private val vad: LocalVad,
    maximumSeconds: Int,
    private val emit: (Long, FloatArray) -> Unit,
) {
    private val segment = FloatArray(maximumSeconds * SAMPLE_RATE)
    private val window = FloatArray(VAD_WINDOW)
    private val preRoll = FloatArray(VAD_WINDOW)
    private var windowSize = 0
    private var windowStart = 0L
    private var preRollSize = 0
    private var preRollStart = 0L
    private var segmentSize = 0
    private var segmentStart = 0L
    private var silenceSamples = 0
    private var continuingSpeech = false

    val retainedStart: Long
        get() = when {
            segmentSize > 0 -> segmentStart
            preRollSize > 0 -> preRollStart
            else -> windowStart
        }

    fun accept(samples: ShortArray, offset: Int, length: Int, start: Long) {
        var consumed = 0
        while (consumed < length) {
            if (windowSize == 0) windowStart = start + consumed
            val count = minOf(VAD_WINDOW - windowSize, length - consumed)
            for (index in 0 until count) window[windowSize + index] = samples[offset + consumed + index] / 32768f
            windowSize += count
            consumed += count
            if (windowSize == VAD_WINDOW) processWindow()
        }
    }

    fun flush() {
        if (windowSize > 0) {
            java.util.Arrays.fill(window, windowSize, VAD_WINDOW, 0f)
            processWindow()
        }
        finish()
        preRollSize = 0
        continuingSpeech = false
        vad.reset()
    }

    private fun processWindow() {
        val count = windowSize
        val speech = vad.probability(window) >= 0.5f
        if (speech || segmentSize > 0 || continuingSpeech) {
            if (segmentSize == 0) {
                segmentStart = if (preRollSize > 0) preRollStart else windowStart
                if (preRollSize > 0) {
                    preRoll.copyInto(segment, 0, 0, preRollSize)
                    segmentSize = preRollSize
                    preRollSize = 0
                }
            }
            var consumed = 0
            while (consumed < count) {
                if (segmentSize == 0) segmentStart = windowStart + consumed
                val take = minOf(segment.size - segmentSize, count - consumed)
                window.copyInto(segment, segmentSize, consumed, consumed + take)
                segmentSize += take
                consumed += take
                if (segmentSize == segment.size) {
                    finish()
                    continuingSpeech = speech
                }
            }
            silenceSamples = if (speech) 0 else silenceSamples + count
            if (silenceSamples >= SAMPLE_RATE / 2) {
                finish()
                continuingSpeech = false
            }
        } else {
            window.copyInto(preRoll, 0, 0, count)
            preRollSize = count
            preRollStart = windowStart
        }
        windowSize = 0
        windowStart += count
    }

    private fun finish() {
        if (segmentSize > 0) {
            val samples = segment.copyOf(segmentSize)
            val start = segmentStart
            segmentSize = 0
            emit(start, samples)
        }
        silenceSamples = 0
    }
}
