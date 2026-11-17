package com.echofold.core.asr

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * 事件准入门：eventId 去重、世代单调、允许标签与文字同世代迟到。
 *
 * 所有断言都落在“可交付事件”上：判定为重复/旧世代/被丢弃时，调用方拿不到任何事件，
 * 因此重复 Health 不可能触发第二次副作用。
 */
class AsrEventGateTest {
    private fun partial(seq: Long, generation: Long = 0L, sessionId: String = SESSION): AsrEvent.Partial =
        AsrEvent.Partial(
            sessionId = sessionId,
            generation = generation,
            seq = seq,
            text = "片段$seq",
            startMs = 0L,
            endMs = 480L,
            modelId = "x-asr-480ms-int8",
            modelVersion = "1.2.0",
        )

    private fun health(seq: Long, generation: Long = 0L): AsrEvent.Health = AsrEvent.Health(
        sessionId = SESSION,
        generation = generation,
        seq = seq,
        rtf = 0.5,
        oldestUnprocessedAgeMs = 0L,
        threadCount = 1,
        memoryBytes = 1L,
        skipCount = 0L,
        queue = QueueMetrics(
            capacity = 8,
            depth = 0,
            highWatermark = 0,
            oldestEnqueuedMonoNs = null,
            newestEnqueuedMonoNs = 0L,
            rejectedCount = 0L,
            blocked = false,
        ),
    )

    private fun seqs(admission: AsrEventGate.Admission): List<Long> = admission.deliverable.map { it.seq }

    @Test
    fun `同一 eventId 重复投递只准入一次`() {
        val gate = AsrEventGate(SESSION)
        val event = partial(1)

        val first = gate.admit(event)
        assertEquals(AsrEventGate.Verdict.ACCEPTED, first.verdict)
        assertEquals(listOf(1L), seqs(first))

        val second = gate.admit(event)
        assertEquals(AsrEventGate.Verdict.DUPLICATE, second.verdict)
        assertTrue(second.deliverable.isEmpty())
        assertFalse(second.dropped)
        assertEquals(1L, gate.deliveredEventCount)
        assertEquals(1L, gate.duplicateEventCount)
    }

    @Test
    fun `重复 Health 不产生额外副作用`() {
        val gate = AsrEventGate(SESSION)
        val sample = health(0)

        assertEquals(AsrEventGate.Verdict.ACCEPTED, gate.admit(sample).verdict)
        val repeated = gate.admit(sample)

        assertEquals(AsrEventGate.Verdict.DUPLICATE, repeated.verdict)
        assertTrue(repeated.deliverable.isEmpty(), "重复健康采样不得再次投递")
        assertEquals(1L, gate.deliveredEventCount)
        assertEquals(1L, gate.duplicateEventCount)
    }

    @Test
    fun `旧世代事件一律拒绝且不推进序号`() {
        val gate = AsrEventGate(SESSION)
        gate.admit(partial(1, generation = 0))

        assertEquals(3L, gate.advanceGeneration(3))

        val stale = gate.admit(partial(2, generation = 0))
        assertEquals(AsrEventGate.Verdict.STALE, stale.verdict)
        assertTrue(stale.deliverable.isEmpty())
        assertEquals(1L, gate.deliveredEventCount, "旧世代事件不得交付")
        assertEquals(1L, gate.staleEventCount)

        val current = gate.admit(partial(0, generation = 3))
        assertEquals(AsrEventGate.Verdict.ACCEPTED, current.verdict)
        assertEquals(listOf(0L), seqs(current))
    }

    @Test
    fun `世代推进是单调的`() {
        val gate = AsrEventGate(SESSION)

        assertEquals(5L, gate.advanceGeneration(5))
        assertEquals(5L, gate.advanceGeneration(2), "较小的世代值不得回退")
        assertEquals(5L, gate.generation)
    }

    @Test
    fun `更高世代立即接管且拒绝旧世代`() {
        val gate = AsrEventGate(SESSION)
        gate.admit(partial(1))
        gate.admit(partial(3))
        val takeover = gate.admit(partial(0, generation = 1))
        assertEquals(listOf(0L), seqs(takeover))
        assertEquals(AsrEventGate.Verdict.STALE, gate.admit(partial(4)).verdict)
    }

    @Test
    fun `序号缺口不阻塞后续事件且迟到事件仍准入`() {
        val gate = AsrEventGate(SESSION)
        assertEquals(listOf(5L), seqs(gate.admit(partial(5))))
        assertEquals(listOf(700L), seqs(gate.admit(partial(700))))
        assertEquals(listOf(6L), seqs(gate.admit(partial(6))))
        assertEquals(3L, gate.deliveredEventCount)
    }

    @Test
    fun `标签缓冲满仍交付FINAL且不等待被驱逐的序号`() {
        val buffer = AsrEventBuffer(1)
        val gate = AsrEventGate(SESSION)
        val speaker = AsrEvent.Speaker(SESSION, 0, 0, 0, 1000, "speaker-1", "CONFIRMED", 1, 0.9, "sensevoice", "1")
        val final = AsrEvent.Final(SESSION, 0, 1, "final-1", "真实文字", 1, 0, 1_000_000_000, 0, 1000, listOf("chunk-1"))
        assertTrue(buffer.offer(speaker))
        assertTrue(buffer.offer(final))
        val delivered = mutableListOf<AsrEvent>()
        buffer.deliver { delivered.addAll(gate.admit(it).deliverable) }
        assertEquals(listOf(final), delivered)
        assertEquals(listOf(speaker), gate.admit(speaker).deliverable)
        assertEquals(AsrEventGate.Verdict.DUPLICATE, gate.admit(speaker).verdict)
    }

    @Test
    fun `长会话的早期事件重放不会重新准入`() {
        val gate = AsrEventGate(SESSION)
        repeat(5000) { gate.admit(partial(it.toLong())) }
        assertEquals(AsrEventGate.Verdict.DUPLICATE, gate.admit(partial(0)).verdict)
    }

    @Test
    fun `其他会话的事件被拒绝`() {
        val gate = AsrEventGate(SESSION)
        assertThrows(IllegalArgumentException::class.java) {
            gate.admit(partial(0, sessionId = "session-2"))
        }
    }

    @Test
    fun `会话参数必须合法`() {
        assertThrows(IllegalArgumentException::class.java) { AsrEventGate(" ") }
    }

    private companion object {
        const val SESSION = "session-1"
    }
}
