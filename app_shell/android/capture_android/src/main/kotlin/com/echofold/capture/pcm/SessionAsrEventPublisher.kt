package com.echofold.capture.pcm

import com.echofold.core.asr.AsrEvent
import com.echofold.core.asr.engine.ModelRef
import com.echofold.core.asr.engine.PcmFrame
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState

/** 将识别器的真实文字回调编码为有序、带音频来源的会话事件。 */
class SessionAsrEventPublisher(
    private val sessionId: String,
    private val model: ModelRef,
    private val chunksFor: (Long, Long) -> List<AudioChunk>,
    private val offer: (AsrEvent) -> Boolean,
    private val wallClockMs: () -> Long = System::currentTimeMillis,
) {
    private var nextSeq = 0L
    private var latestFrame: PcmFrame? = null
    private var segmentStart: PcmFrame? = null
    private var lastPartial: String? = null
    private var generation = 0L
    private var committedEndMs = 0L
    private var committedEndMonoNs: Long? = null
    private var latestGapEndMs = 0L

    @Synchronized
    fun onPcmFrame(frame: PcmFrame) {
        check(frame.sessionId == sessionId) { "ASR 事件 PCM 会话不匹配" }
        latestFrame = frame
        if (segmentStart == null) segmentStart = frame
    }

    @Synchronized
    fun partial(text: String) {
        if (text.isBlank() || text == lastPartial) return
        val frame = latestFrame ?: return
        val startMs = segmentStart!!.capturedStartMs
        val endMs = maxOf(startMs, frameEndMs(frame))
        val event = AsrEvent.Partial(
            sessionId = sessionId,
            generation = generation,
            seq = nextSeq,
            text = text,
            startMs = startMs,
            endMs = endMs,
            modelId = model.modelId,
            modelVersion = model.modelVersion,
        )
        if (offer(event)) {
            nextSeq++
            lastPartial = text
        }
    }

    @Synchronized
    fun final(text: String) {
        val frame = latestFrame ?: return
        if (text.isBlank()) {
            resetSegment()
            return
        }
        val startFrame = segmentStart ?: frame
        val startMs = startFrame.capturedStartMs
        val endMs = maxOf(startMs, frameEndMs(frame))
        timedFinal(text, startMs, endMs, startFrame.monoNs, maxOf(startFrame.monoNs, frameEndMonoNs(frame)))
        resetSegment()
    }

    @Synchronized
    fun timedFinal(text: String, startMs: Long, endMs: Long, startMonoNs: Long, endMonoNs: Long) {
        if (text.isBlank() || startMs < latestGapEndMs) return
        val referencedChunks = chunksFor(startMs, endMs)
            .filter { chunk ->
                val chunkStart = chunk.capturedStartMs
                val chunkEnd = chunk.capturedEndMs
                when {
                    chunkStart != null && chunkEnd != null -> chunkStart <= endMs && chunkEnd >= startMs
                    chunk.state == ChunkState.PLACEHOLDER || chunk.state == ChunkState.OPEN -> true
                    else -> false
                }
            }
            .map(AudioChunk::id)
            .distinct()
        check(referencedChunks.isNotEmpty()) { "识别结果没有可引用的音频块：$startMs..$endMs" }
        val seq = nextSeq
        val event = AsrEvent.Final(
            sessionId = sessionId,
            generation = generation,
            seq = seq,
            finalId = "$sessionId:final:$seq",
            text = text,
            finalizedAtUtcMs = wallClockMs(),
            captureStartedMonoNs = startMonoNs,
            captureEndedMonoNs = endMonoNs,
            capturedStartMs = startMs,
            capturedEndMs = endMs,
            chunkIds = referencedChunks,
            modelId = model.modelId,
            modelVersion = model.modelVersion,
        )
        val accepted = offer(event)
        // EventDelivery 返回 false 时保留唯一待发 FINAL；同步抛错终止该生产者。
        nextSeq++
        lastPartial = null
        check(accepted) { "ASR 事件队列已满，FINAL 已暂存并停止会话" }
        if (endMs >= committedEndMs) {
            committedEndMs = endMs
            committedEndMonoNs = endMonoNs
        }
    }

    /** 在旧推理返回后提交缺口；已发布 FINAL 不会被缺口覆盖。 */
    @Synchronized
    fun gap(overload: AsrOverload) {
        if (overload.generation <= generation) return
        val startMs = committedEndMs
        val endMs = overload.capturedEndMs
        generation = overload.generation
        if (endMs <= startMs) {
            resetSegment()
            return
        }
        val startMonoNs = committedEndMonoNs ?: segmentStart?.monoNs ?: overload.captureStartedMonoNs
        val chunkIds = chunksFor(startMs, endMs).filter { chunk ->
            val start = chunk.capturedStartMs
            val end = chunk.capturedEndMs
            if (start != null && end != null) start < endMs && end > startMs
            else chunk.state == ChunkState.PLACEHOLDER || chunk.state == ChunkState.OPEN
        }.map(AudioChunk::id).distinct()
        check(chunkIds.isNotEmpty()) { "识别缺口没有可回听的音频块：$startMs..$endMs" }
        val event = AsrEvent.Gap(
            sessionId, generation, nextSeq, "$sessionId:gap:$generation", wallClockMs(),
            startMonoNs, maxOf(startMonoNs, overload.captureEndedMonoNs), startMs, endMs,
            "ASR_OVERLOAD", chunkIds, model.modelId, model.modelVersion,
            overload.capturedEndMs - overload.capturedStartMs,
        )
        val accepted = offer(event)
        nextSeq++
        check(accepted) { "ASR 事件队列已满，GAP 已暂存并停止会话" }
        committedEndMs = endMs
        committedEndMonoNs = overload.captureEndedMonoNs
        latestGapEndMs = endMs
        resetSegment()
    }

    @Synchronized
    fun speaker(startMs: Long, endMs: Long, speakerId: String?, status: String, revision: Long, confidence: Double?) {
        if (startMs < latestGapEndMs) return
        val event = AsrEvent.Speaker(sessionId, generation, nextSeq, startMs, endMs,
            speakerId, status, revision, confidence, model.modelId, model.modelVersion)
        if (offer(event)) nextSeq++
    }

    @Synchronized
    fun speakerFailure(message: String) {
        val event = AsrEvent.Health(sessionId, generation, nextSeq, 0.0, 0, 1, 0, 0,
            com.echofold.core.asr.QueueMetrics(0, 0, 0, null, 0, 0, false),
            "SPEAKER_UNAVAILABLE", message)
        if (offer(event)) nextSeq++
    }

    private fun resetSegment() {
        latestFrame = null
        segmentStart = null
        lastPartial = null
    }

    private fun frameEndMs(frame: PcmFrame): Long =
        frame.capturedStartMs + frame.length * 1000L / frame.sampleRate

    private fun frameEndMonoNs(frame: PcmFrame): Long =
        frame.monoNs + frame.length * 1_000_000_000L / frame.sampleRate
}
