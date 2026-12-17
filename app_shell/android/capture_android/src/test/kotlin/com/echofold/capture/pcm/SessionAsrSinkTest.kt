package com.echofold.capture.pcm

import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.AsrEngineException
import com.echofold.core.asr.engine.PcmFrame
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.util.concurrent.atomic.AtomicInteger

class SessionAsrSinkTest {
    private class Engine : AsrEngine {
        val frames = mutableListOf<PcmFrame>()
        var closed = 0
        var flushed = 0
        var failure: Exception? = null
        override fun initialize(config: AsrConfig) {}
        override fun acceptPcm(frame: PcmFrame) {
            failure?.let { throw it }
            frames += frame
        }
        override fun flushSegment() { flushed++ }
        override fun close() { closed++ }
    }

    private fun frame(session: String = "s", rate: Int = 16_000) = PcmFrame(
        sessionId = session, frameIndex = 0, monoNs = 10, capturedStartMs = 0,
        sampleRate = rate, samples = shortArrayOf(10, 20),
    )

    @Test
    fun `接受的PCM帧到达固定引擎且会话关闭释放引擎`() {
        val engine = Engine()
        val sink = SessionAsrSink("s", engine)
        val accepted = frame()
        sink.accept(accepted)
        assertSame(accepted, engine.frames.single())
        sink.close()
        sink.close()
        assertEquals(1, engine.closed)
        assertThrows(AsrEngineException::class.java) { sink.accept(frame()) }
    }

    @Test
    fun `拒绝其他会话并保留原始采样率交给引擎重采样`() {
        val engine = Engine()
        val sink = SessionAsrSink("s", engine)
        assertThrows(AsrEngineException::class.java) { sink.accept(frame(session = "other")) }
        val original = frame(rate = 48_000)
        sink.accept(original)
        assertSame(original, engine.frames.single())
    }

    @Test
    fun `推理故障显式报告且向分发器抛出`() {
        val engine = Engine().apply { failure = IllegalStateException("runtime stopped") }
        val reported = AtomicInteger()
        val sink = SessionAsrSink("s", engine) { reported.incrementAndGet() }
        val error = assertThrows(AsrEngineException::class.java) { sink.accept(frame()) }
        assertEquals("ASR PCM 处理失败：runtime stopped", error.message)
        assertEquals(1, reported.get())
    }

    @Test
    fun `终止故障后不重放PCM不再冲刷且只报告一次`() {
        val engine = Engine().apply { failure = AsrEngineException("FINAL过载") }
        val reported = AtomicInteger()
        val sink = SessionAsrSink("s", engine) { reported.incrementAndGet() }
        val failure = assertThrows(AsrEngineException::class.java) { sink.accept(frame()) }
        engine.failure = null
        assertSame(failure, assertThrows(AsrEngineException::class.java) { sink.accept(frame()) })
        assertSame(failure, assertThrows(AsrEngineException::class.java) { sink.finishSegment() })
        assertTrue(engine.frames.isEmpty())
        assertEquals(0, engine.flushed)
        assertEquals(1, reported.get())
        sink.close()
        sink.close()
        assertEquals(1, engine.closed)
    }
    @Test
    fun `暂停结束当前语句后可继续且关闭只释放一次`() {
        val engine = Engine()
        val sink = SessionAsrSink("s", engine)
        sink.accept(frame())
        sink.finishSegment()
        sink.accept(frame())
        sink.finishSegment()
        sink.close()
        sink.close()
        assertEquals(2, engine.flushed)
        assertEquals(1, engine.closed)
    }
}
