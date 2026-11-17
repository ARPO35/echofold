package com.echofold.asr.engine

import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.ModelRef
import com.echofold.core.asr.engine.PcmFrame
import org.junit.jupiter.api.Assertions.*
import org.junit.jupiter.api.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** 只替换应用自己的推理边界；不提供任何虚构 sherpa 类。 */
class LocalSpeechRuntimeTest {
    private val config = AsrConfig(ModelRef("sensevoice", "1", "install", "a".repeat(64)))

    @Test
    fun `one frame crossing hard cut retains exact tail and input timestamps`() {
        val backend = Backend()
        val texts = ArrayList<LocalSpeechSegment>()
        val spans = ArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, { synchronized(spans) { spans.add(it) } }, {})
            engine.initialize(config)
            engine.acceptPcm(frame("s", 96_123, captured = 100, mono = 2_000_000_000))
            engine.close()
        }
        assertEquals(listOf(96_000, 123), backend.lengths)
        assertEquals(listOf(100L, 6100L), texts.map { it.capturedStartMs })
        assertEquals(listOf(6100L, 6107L), texts.map { it.capturedEndMs })
        assertEquals(8_007_687_500L, texts.last().captureEndedMonoNs)
        assertTrue(spans.any { it.status == "PENDING" && it.capturedStartMs == 6100L && it.speakerId == null })
    }

    @Test
    fun `pause excludes wall time retains speaker identity and close drains callbacks`() {
        val backend = Backend()
        val texts = ArrayList<LocalSpeechSegment>()
        val spans = ArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, { synchronized(spans) { spans.add(it) } }, {})
            engine.initialize(config)
            engine.acceptPcm(frame("s", 24_000, mono = 1_000_000_000))
            engine.flushSegment()
            engine.acceptPcm(frame("s", 24_000, captured = 1500, mono = 10_000_000_000))
            engine.close()
            val count = spans.size
            engine.close()
            assertEquals(count, spans.size)
        }
        assertEquals(listOf(0L, 1500L), texts.map { it.capturedStartMs })
        assertEquals(listOf(2_500_000_000L, 11_500_000_000L), texts.map { it.captureEndedMonoNs })
        assertEquals(listOf("speaker-1", "speaker-1"), spans.filter { it.status == "CONFIRMED" }.map { it.speakerId })
    }

    @Test
    fun `silence alone produces no hallucinated text and speech ends on silence`() {
        val backend = Backend()
        val texts = ArrayList<LocalSpeechSegment>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, {}, {})
            engine.initialize(config)
            engine.acceptPcm(frame("s", 16_384, value = 0))
            assertTrue(texts.isEmpty())
            engine.acceptPcm(frame("s", 16_384, captured = 1024))
            engine.acceptPcm(frame("s", 8192, captured = 2048, value = 0))
            assertEquals(1, texts.size)
            engine.close()
        }
        assertEquals(992L, texts.single().capturedStartMs)
    }

    @Test
    fun `speaker model and consumer failures cannot terminate text or session close`() {
        val backend = Backend().apply { failSpeaker = true }
        val texts = ArrayList<LocalSpeechSegment>()
        val failures = java.util.concurrent.CopyOnWriteArrayList<String>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, { throw IllegalStateException("consumer") }, {
                failures.add(it)
                throw IllegalStateException("failure consumer")
            })
            engine.initialize(config)
            engine.acceptPcm(frame("s", 48_000))
            assertDoesNotThrow { engine.close() }
        }
        assertEquals(1, texts.size)
        assertTrue(failures.any { it.contains("声纹推理不可用") })
        assertTrue(failures.any { it.contains("事件交付失败") })
    }

    @Test
    fun `continuous speech changing speaker yields separate identities without VAD endpoint`() {
        val spans = java.util.concurrent.CopyOnWriteArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(Backend(), {}).use { runtime ->
            val engine = runtime.newSession("s", {}, spans::add, {})
            engine.initialize(config)
            val pcm = ShortArray(48_000) { if (it < 24_000) 1000 else 2000 }
            engine.acceptPcm(PcmFrame("s", 0, 0, 0, 16_000, pcm))
            engine.close()
        }
        assertEquals(listOf("speaker-1", "speaker-2"), spans.filter { it.status == "CONFIRMED" }.map { it.speakerId })
        assertEquals(listOf(0L, 1500L), spans.filter { it.status == "CONFIRMED" }.map { it.capturedStartMs })
    }

    @Test
    fun `change inside speaker window remains pending rather than assigning mixed identity`() {
        val spans = java.util.concurrent.CopyOnWriteArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(Backend(), {}).use { runtime ->
            val engine = runtime.newSession("s", {}, spans::add, {})
            engine.initialize(config)
            val pcm = ShortArray(24_000) { if (it < 12_000) 1000 else 2000 }
            engine.acceptPcm(PcmFrame("s", 0, 0, 0, 16_000, pcm))
            engine.close()
        }
        assertTrue(spans.isNotEmpty())
        assertTrue(spans.all { it.status == "PENDING" && it.speakerId == null })
    }

    @Test
    fun `new session has fresh anonymous identities while sharing weights`() {
        val backend = Backend()
        val spans = java.util.concurrent.CopyOnWriteArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            for ((id, value) in listOf("first" to 1000, "second" to 2000)) {
                val engine = runtime.newSession(id, {}, spans::add, {})
                engine.initialize(config)
                engine.acceptPcm(frame(id, 24_000, value = value.toShort()))
                engine.close()
            }
            assertFalse(backend.closed)
        }
        assertTrue(backend.closed)
        assertEquals(listOf("speaker-1", "speaker-1"), spans.filter { it.status == "CONFIRMED" }.map { it.speakerId })
    }

    @Test
    fun `discard drops unrecognized tail and late speaker work without resetting identity state`() {
        val backend = Backend()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        backend.beforeEmbedding = { entered.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
        val texts = ArrayList<LocalSpeechSegment>()
        val spans = java.util.concurrent.CopyOnWriteArrayList<LocalSpeakerSpan>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, spans::add, {})
            engine.initialize(config)
            engine.acceptPcm(frame("s", 24_000))
            engine.flushSegment()
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            engine.acceptPcm(frame("s", 1000, captured = 1500))
            engine.discardPendingAudio()
            release.countDown()
            engine.acceptPcm(frame("s", 1000, captured = 3000))
            engine.close()
        }
        assertEquals(listOf(0L, 3000L), texts.map { it.capturedStartMs })
        assertTrue(spans.none { it.status == "CONFIRMED" })
    }

    @Test
    fun `bounded speaker queue reports overflow while all text continues`() {
        val backend = Backend()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        backend.beforeEmbedding = { entered.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
        val texts = ArrayList<LocalSpeechSegment>()
        val failures = java.util.concurrent.CopyOnWriteArrayList<String>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, {}, failures::add)
            engine.initialize(config)
            try {
                repeat(8) { index ->
                    engine.acceptPcm(frame("s", 24_000, captured = index * 1500L))
                    engine.flushSegment()
                    if (index == 0) assertTrue(entered.await(5, TimeUnit.SECONDS))
                }
                assertEquals(8, texts.size)
                assertTrue(failures.any { it.contains("积压") })
            } finally {
                release.countDown()
                engine.close()
            }
        }
    }

    @Test
    fun `subwindow utterance flush preserves every sample and offset view`() {
        val backend = Backend()
        val texts = ArrayList<LocalSpeechSegment>()
        LocalSpeechRuntime(backend, {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, {}, {})
            engine.initialize(config)
            engine.acceptPcm(PcmFrame("s", 0, 5_000_000_000, 500, SAMPLE_RATE,
                ShortArray(500) { 1000 }, offset = 100, length = 123))
            engine.close()
        }
        assertEquals(listOf(123), backend.lengths)
        assertEquals(500L, texts.single().capturedStartMs)
        assertEquals(5_007_687_500L, texts.single().captureEndedMonoNs)
    }

    @Test
    fun `input gap discards pending audio instead of joining separate intervals`() {
        val texts = ArrayList<LocalSpeechSegment>()
        LocalSpeechRuntime(Backend(), {}).use { runtime ->
            val engine = runtime.newSession("s", texts::add, {}, {})
            engine.initialize(config)
            engine.acceptPcm(frame("s", 1000))
            engine.acceptPcm(frame("s", 1000, captured = 3000))
            engine.close()
        }
        assertEquals(3000L, texts.single().capturedStartMs)
        assertEquals(3062L, texts.single().capturedEndMs)
    }

    private fun frame(id: String, length: Int, captured: Long = 0, mono: Long = 0, value: Short = 1000) =
        PcmFrame(id, 0, mono, captured, SAMPLE_RATE, ShortArray(length) { value })

    private class Backend : LocalSpeechBackend {
        val lengths = ArrayList<Int>()
        var failSpeaker = false
        var closed = false
        var beforeEmbedding: () -> Unit = {}
        override fun recognize(samples: FloatArray): String { lengths.add(samples.size); return "文字" }
        override fun newVad(): LocalVad = object : LocalVad {
            override fun probability(window: FloatArray): Float = if (window.any { it != 0f }) 1f else 0f
            override fun reset() = Unit
            override fun close() = Unit
        }
        override fun embedding(samples: FloatArray): FloatArray {
            beforeEmbedding()
            if (failSpeaker) throw UnsatisfiedLinkError("speaker native")
            return if (samples.first() < 1500f / 32768) floatArrayOf(1f, 0f) else floatArrayOf(0f, 1f)
        }
        override fun close() { closed = true }
    }
}
