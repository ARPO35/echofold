package com.echofold.capture.pcm

import com.echofold.core.asr.AsrEvent
import com.echofold.core.asr.AsrEventBuffer
import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.ModelRef
import com.echofold.core.asr.engine.PcmFrame
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState
import com.echofold.core.model.DispatchState
import com.echofold.capture.service.SessionAsrEventDelivery
import org.junit.jupiter.api.Assertions.*
import org.junit.jupiter.api.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class AsrOverloadTest {
    private val model = ModelRef("model", "v1", "install", "a".repeat(64))
    private val chunks = listOf(AudioChunk("s-0", "s", 0, ChunkState.OPEN, "tmp", null, 1, null,
        null, null, 0, null, null, null, null, null, null, null, 0))

    private class Sink : OverloadAwareAsrSink {
        val accepted = mutableListOf<PcmFrame>()
        val invalidated = mutableListOf<AsrOverload>()
        val reset = mutableListOf<AsrOverload>()
        override fun accept(frame: PcmFrame) { accepted += frame }
        override fun invalidatePending(overload: AsrOverload) { invalidated += overload }
        override fun resetAfterOverload(overload: AsrOverload) { reset += overload }
    }

    @Test fun `短读按实际时间扩容且十五秒整不跳读编码保留全部帧`() {
        val sink = Sink()
        val encoded = mutableListOf<Long>()
        val dispatcher = PcmDispatcher("s", 1000, listOf(
            LaneSubscription("asr", 100, sink),
            LaneSubscription("encoder", 2, object : EncoderSink {
                override fun accept(frame: PcmFrame) { encoded += frame.frameIndex }
            }),
        ))
        for (index in 0L..1500L) {
            assertTrue(dispatcher.hasCapacity())
            assertEquals(DispatchResult.Accepted(index), dispatcher.submit(index, index * 10_000_000,
                index * 10, ShortArray(10)))
            dispatcher.drain("encoder")
        }
        assertTrue(sink.invalidated.isEmpty())
        assertEquals(1501, dispatcher.metricsOf("asr")!!.depth)
        assertTrue(dispatcher.metricsOf("asr")!!.capacityFrames >= 1501)
        dispatcher.submit(1501, 15_010_000_000, 15_010, ShortArray(3))
        dispatcher.drain("encoder")
        val gap = sink.invalidated.single()
        assertEquals(0L, gap.capturedStartMs)
        assertEquals(15_010L, gap.capturedEndMs)
        assertEquals(15_010_000_000L, gap.captureEndedMonoNs)
        assertEquals(1, dispatcher.metricsOf("asr")!!.depth)
        assertEquals(1502, encoded.size)
        dispatcher.drain("asr")
        assertEquals(listOf(1501L), sink.accepted.map { it.frameIndex })
        assertEquals(3, sink.accepted.single().length, "跳读保留最新短尾")
        assertEquals(listOf(gap), sink.reset)
        assertEquals(0, dispatcher.totalDepth())
        assertEquals(DispatchState.RUNNING, dispatcher.state)
    }

    @Test fun `暂停的单调时钟间隙不算有效音频积压且AAC满不提前发布GAP`() {
        val sink = Sink()
        val dispatcher = PcmDispatcher("s", 1000, listOf(
            LaneSubscription("asr", 1, sink),
            LaneSubscription("encoder", 1, object : EncoderSink { override fun accept(frame: PcmFrame) {} }),
        ))
        dispatcher.submit(0, 0, 0, ShortArray(10))
        dispatcher.drain("encoder")
        dispatcher.submit(1, 300_000_000_000, 10, ShortArray(10))
        assertTrue(sink.invalidated.isEmpty())
        assertFalse(dispatcher.hasCapacity())
        assertTrue(dispatcher.submit(2, 400_000_000_000, 20_000, ShortArray(10)) is DispatchResult.Backpressured)
        assertTrue(sink.invalidated.isEmpty())
        dispatcher.drain("encoder")
        dispatcher.drain("asr")
        assertEquals(listOf(0L, 1L), sink.accepted.map { it.frameIndex })
    }

    @Test fun `在途解码不锁采集且多次过载合并后旧FINAL先于GAP新短尾仍出字`() {
        val events = mutableListOf<AsrEvent>()
        val publisher = SessionAsrEventPublisher("s", model, { _, _ -> chunks }, { events += it; true })
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val workerFailure = AtomicReference<Throwable?>()
        val engine = object : AsrEngine {
            var resets = 0
            var tail: PcmFrame? = null
            override fun initialize(config: AsrConfig) {}
            override fun acceptPcm(frame: PcmFrame) {
                publisher.onPcmFrame(frame)
                if (frame.frameIndex == 0L) {
                    entered.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    publisher.timedFinal("旧句", 0, 1000, 0, 1_000_000_000)
                } else tail = frame
            }
            override fun discardPendingAudio() { resets++; tail = null }
            override fun flushSegment() {
                tail?.let { publisher.timedFinal("尾句", it.capturedStartMs,
                    it.capturedStartMs + it.length, it.monoNs, it.monoNs + it.length * 1_000_000L) }
                tail = null
            }
            override fun close() {}
        }
        val sink = SessionAsrSink("s", AsrConfig(model), engine, onOverload = publisher::gap)
        var encoded = 0
        val dispatcher = PcmDispatcher("s", 1000, listOf(
            LaneSubscription("asr", 1, sink),
            LaneSubscription("encoder", 1, object : EncoderSink {
                override fun accept(frame: PcmFrame) { encoded += frame.length }
            }),
        ))
        dispatcher.submit(0, 0, 0, ShortArray(1000))
        dispatcher.drain("encoder")
        val worker = Thread {
            try { dispatcher.drain("asr") } catch (error: Throwable) { workerFailure.set(error) }
        }
        worker.start()
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            for (index in 1L..32L) {
                assertTrue(dispatcher.hasCapacity())
                assertTrue(dispatcher.submit(index, index * 1_000_000_000, index * 1000,
                    ShortArray(if (index == 32L) 3 else 1000)) is DispatchResult.Accepted)
                dispatcher.drain("encoder")
                assertTrue(dispatcher.metricsOf("asr")!!.depth <= dispatcher.metricsOf("asr")!!.capacityFrames)
            }
            assertEquals(32_003, encoded)
            assertTrue(events.isEmpty())
            release.countDown()
            worker.join(5000)
            assertFalse(worker.isAlive)
            assertNull(workerFailure.get())
            sink.finishSegment()
            val gap = events.filterIsInstance<AsrEvent.Gap>().single()
            assertEquals(1000L, gap.capturedStartMs, "在途真实 FINAL 不得被缺口覆盖")
            assertEquals(32_000L, gap.capturedEndMs)
            assertEquals(2L, gap.generation)
            assertEquals(listOf("s-0"), gap.chunkIds)
            assertEquals(listOf("旧句", "尾句"), events.filterIsInstance<AsrEvent.Final>().map { it.text })
            assertEquals(32_003L, (events.last() as AsrEvent.Final).capturedEndMs)
            assertEquals(listOf(0L, 2L, 2L), events.map { it.generation })
            publisher.timedFinal("迟到旧结果", 0, 1000, 0, 1_000_000_000)
            publisher.speaker(0, 1000, "speaker-1", "CONFIRMED", 1, 0.9)
            assertEquals(3, events.size, "旧回调不能覆盖已提交 GAP")
            assertEquals(1, engine.resets)
            assertEquals(0, dispatcher.totalDepth())
        } finally {
            release.countDown()
            worker.join(5000)
            sink.close()
        }
    }

    @Test fun `满事件队列保留GAP原事件并在重试时仅投递一次`() {
        val buffer = AsrEventBuffer(1)
        val delivery = SessionAsrEventDelivery(buffer)
        val publisher = SessionAsrEventPublisher("s", model, { _, _ -> chunks }, delivery::offer)
        publisher.timedFinal("证据", 0, 10, 0, 10_000_000)
        val gap = AsrOverload(10, 16_000, 10_000_000, 16_000_000_000, 1)
        assertThrows(IllegalStateException::class.java) { publisher.gap(gap) }
        val events = mutableListOf<AsrEvent>()
        buffer.deliver(events::add)
        delivery.retryPending()
        buffer.deliver(events::add)
        delivery.retryPending()
        buffer.deliver(events::add)
        assertEquals(2, events.size)
        assertEquals(10L, (events.last() as AsrEvent.Gap).capturedStartMs)
        assertEquals("s:1:gap:1", events.last().eventId)
    }
}
