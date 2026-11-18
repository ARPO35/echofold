package com.echofold.app.recordings

import com.echofold.capture.service.SessionAccessException
import com.echofold.core.chunk.ChunkPaths
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState
import com.echofold.core.model.ClockAnchor
import com.echofold.core.model.ClockQuality
import com.echofold.core.model.DispatchState
import com.echofold.core.model.RecordingSession
import com.echofold.core.model.SessionStatus
import com.echofold.core.session.FileSessionStore
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** 音频导出：只用完整 SEALED 块、格式兼容不重编码、失败/取消不留产物、源块不变。 */
class AudioExportCoordinatorTest {
    @TempDir lateinit var root: File

    private class FakeGate(var active: String? = null) : SessionAccessGate {
        var openReads = 0

        override val activeRecordingSessionId: String? get() = active

        override fun beginRead(sessionId: String): AutoCloseable {
            if (active == sessionId) throw SessionAccessException("SESSION_ACTIVE", "录音进行中")
            openReads++
            return AutoCloseable { openReads-- }
        }

        override fun beginDelete(sessionId: String) {}

        override fun endDelete(sessionId: String) {}
    }

    private class FakeEngine(
        private val blockUntilCancel: Boolean = false,
        private val failure: Exception? = null,
    ) : AudioExportEngine {
        var calls = 0
        var lastPlan: AudioExportPlan? = null
        val started = CountDownLatch(1)
        var targetBytes: ByteArray? = null

        override fun export(plan: AudioExportPlan, target: File, checkCancelled: () -> Boolean): ExportProduct {
            calls++
            lastPlan = plan
            started.countDown()
            if (blockUntilCancel) {
                while (!checkCancelled()) Thread.sleep(5)
                throw ExportCancelledException()
            }
            failure?.let { throw it }
            val bytes = ByteArray(32) { 7 }
            target.writeBytes(bytes)
            targetBytes = bytes
            return ExportProduct(target.absolutePath, 6_000L, "aac", 192_000, 16_000)
        }
    }

    private class FakeVerifier(
        private val durationMs: Long = 6_000L,
        private val failure: RecordingChannelException? = null,
    ) : ExportProductVerifier {
        var calls = 0
        var expected: Long = -1L
        var seen: File? = null

        override fun verify(file: File, expectedDurationMs: Long): Long {
            calls++
            expected = expectedDurationMs
            seen = file
            failure?.let { throw it }
            return durationMs
        }
    }

    private class Fixture(
        root: File,
        val engine: FakeEngine,
        val verifier: FakeVerifier,
        val gate: FakeGate = FakeGate(),
        space: Long = 10_000_000L,
    ) {
        val outputDir = File(root, "exports")
        val coordinator =
            AudioExportCoordinator(
                root,
                outputDir,
                engine,
                verifier,
                gate,
                { runnable -> runnable.run() },
                { space },
            )
    }

    private fun createSession(id: String) {
        FileSessionStore(File(root, "sessions.json")).create(
            RecordingSession(
                id, SessionStatus.IDLE, DispatchState.BLOCKED, 1_000L,
                null, null, null, null, 0,
                ClockAnchor(id, 1_000L, 1_000_000L, ClockQuality.DEVICE_BOOT_BASED),
            ),
        )
    }

    private fun chunk(
        sessionId: String,
        seq: Int,
        state: ChunkState = ChunkState.SEALED,
        startMs: Long = seq * 3_000L,
        endMs: Long = (seq + 1) * 3_000L,
        codec: String? = "AAC-LC/aac",
        sampleRate: Int? = 16_000,
        bitRate: Int? = 192_000,
        payload: ByteArray = ByteArray(64),
    ): AudioChunk {
        val repository = FileChunkRepository(File(root, "chunks.json"))
        val tempRelative = ChunkPaths.tempPath(sessionId, seq)
        File(root, tempRelative).apply {
            parentFile!!.mkdirs()
            writeBytes(ByteArray(8))
        }
        val placeholder = repository.allocatePlaceholder(sessionId, seq, tempRelative, 1_000L)
        val sealed = state == ChunkState.SEALED
        val finalRelative = if (sealed) ChunkPaths.finalPathOf(tempRelative) else null
        if (finalRelative != null) File(root, finalRelative).writeBytes(payload)
        val chunk =
            placeholder.copy(
                state = state,
                finalPath = finalRelative,
                sealedAtUtcMs = if (sealed) 2_000L else null,
                captureStartedMonoNs = 0L,
                captureEndedMonoNs = 3_000_000_000L,
                capturedStartMs = startMs,
                capturedEndMs = endMs,
                codec = codec,
                sampleRate = sampleRate,
                bitRate = bitRate,
                durationMs = if (sealed) endMs - startMs else null,
                checksum = if (sealed) "c".repeat(64) else null,
            )
        repository.update(chunk)
        return chunk
    }

    private fun export(
        fixture: Fixture,
        sessionId: String,
        exportId: String = UUID.randomUUID().toString(),
        allowReencode: Boolean = false,
    ): Pair<Result<Map<String, Any?>>, String> {
        val result = AtomicReference<Result<Map<String, Any?>>>()
        val latch = CountDownLatch(1)
        fixture.coordinator.export(sessionId, exportId, allowReencode) {
            result.set(it)
            latch.countDown()
        }
        assertTrue(latch.await(5, TimeUnit.SECONDS), "导出未在超时内完成")
        return result.get() to exportId
    }

    private fun errorCode(result: Result<Map<String, Any?>>): String =
        (result.exceptionOrNull() as RecordingChannelException).code

    @Test
    fun `密封块按顺序转封装并无重编码返回真实参数`() {
        createSession("session-a")
        val first = chunk("session-a", 0)
        val second = chunk("session-a", 1)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())

        val (result, exportId) = export(fixture, "session-a")
        assertTrue(result.isSuccess)
        val product = result.getOrThrow()
        assertEquals(File(fixture.outputDir, "$exportId.m4a").absolutePath, product["path"])
        assertEquals(6_000L, product["durationMs"])
        assertEquals("aac", product["codec"])
        assertEquals(192_000, product["bitRate"])
        assertEquals(16_000, product["sampleRate"])

        val plan = fixture.engine.lastPlan!!
        assertFalse(plan.reencode)
        assertEquals(listOf(first.id, second.id), plan.inputs.map { it.chunkId })
        assertEquals(listOf(0L, 3_000L), plan.inputs.map { it.capturedStartMs })
        assertEquals(6_000L, fixture.verifier.expected)
        assertTrue(File(root, first.finalPath!!).isFile)
        assertEquals(64, File(root, first.finalPath!!).length())
        assertTrue(fixture.outputDir.listFiles()!!.none { it.name.endsWith(".partial.m4a") })
        assertEquals(0, fixture.gate.openReads)
    }

    @Test
    fun `存在未封存块时拒绝导出且不调用引擎`() {
        createSession("session-a")
        chunk("session-a", 0)
        chunk("session-a", 1, state = ChunkState.SEALING)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "session-a")
        assertEquals("EXPORT_FAILED", errorCode(result))
        assertEquals(0, fixture.engine.calls)
        assertEquals(0, fixture.gate.openReads)
    }

    @Test
    fun `会话没有音频块时明确失败`() {
        createSession("session-a")
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "session-a")
        assertEquals("EXPORT_FAILED", errorCode(result))
        assertEquals(0, fixture.engine.calls)
    }

    @Test
    fun `未知会话返回 SESSION_NOT_FOUND`() {
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "missing")
        assertEquals("SESSION_NOT_FOUND", errorCode(result))
    }

    @Test
    fun `格式不一致且未确认时返回 REENCODE_REQUIRED`() {
        createSession("session-a")
        chunk("session-a", 0)
        chunk("session-a", 1, sampleRate = 44_100)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "session-a")
        assertEquals("REENCODE_REQUIRED", errorCode(result))
        assertEquals(0, fixture.engine.calls)
    }

    @Test
    fun `格式不一致但允许重编码时走重编码路径`() {
        createSession("session-a")
        chunk("session-a", 0)
        chunk("session-a", 1, bitRate = 128_000)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "session-a", allowReencode = true)
        assertTrue(result.isSuccess)
        assertTrue(fixture.engine.lastPlan!!.reencode)
    }

    @Test
    fun `空间不足返回 EXPORT_NO_SPACE 且不调用引擎`() {
        createSession("session-a")
        chunk("session-a", 0)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier(), space = 1_000L)
        val (result, _) = export(fixture, "session-a")
        assertEquals("EXPORT_NO_SPACE", errorCode(result))
        assertEquals(0, fixture.engine.calls)
    }

    @Test
    fun `录音中的会话拒绝导出`() {
        createSession("session-a")
        chunk("session-a", 0)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier(), FakeGate(active = "session-a"))
        val (result, _) = export(fixture, "session-a")
        assertEquals("SESSION_ACTIVE", errorCode(result))
        assertEquals(0, fixture.engine.calls)
    }

    @Test
    fun `取消清理临时产物且不产生成功文件`() {
        createSession("session-a")
        val source = chunk("session-a", 0)
        val engine = FakeEngine(blockUntilCancel = true)
        val fixture = Fixture(root, engine, FakeVerifier())
        val exportId = UUID.randomUUID().toString()
        val result = AtomicReference<Result<Map<String, Any?>>>()
        val latch = CountDownLatch(1)
        fixture.coordinator.export("session-a", exportId, false) {
            result.set(it)
            latch.countDown()
        }
        assertTrue(engine.started.await(5, TimeUnit.SECONDS))
        assertTrue(fixture.coordinator.cancel(exportId))
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        assertEquals("EXPORT_CANCELLED", errorCode(result.get()))
        assertFalse(File(fixture.outputDir, "$exportId.m4a").exists())
        assertTrue(fixture.outputDir.listFiles()!!.none { it.name.endsWith(".partial.m4a") })
        assertEquals(64, File(root, source.finalPath!!).length())
        assertEquals(0, fixture.gate.openReads)
    }

    @Test
    fun `引擎失败清理临时产物且源块不变`() {
        createSession("session-a")
        val source = chunk("session-a", 0)
        val fixture = Fixture(root, FakeEngine(failure = IllegalStateException("muxer boom")), FakeVerifier())
        val (result, exportId) = export(fixture, "session-a")
        assertEquals("EXPORT_FAILED", errorCode(result))
        assertFalse(File(fixture.outputDir, "$exportId.m4a").exists())
        assertTrue(fixture.outputDir.listFiles()!!.none { it.name.endsWith(".partial.m4a") })
        assertEquals(64, File(root, source.finalPath!!).length())
    }

    @Test
    fun `产物校验失败不提交成功文件`() {
        createSession("session-a")
        chunk("session-a", 0)
        val verifier = FakeVerifier(failure = RecordingChannelException("EXPORT_FAILED", "时长不符"))
        val fixture = Fixture(root, FakeEngine(), verifier)
        val (result, exportId) = export(fixture, "session-a")
        assertEquals("EXPORT_FAILED", errorCode(result))
        assertFalse(File(fixture.outputDir, "$exportId.m4a").exists())
        assertTrue(fixture.outputDir.listFiles()!!.none { it.name.endsWith(".partial.m4a") })
        assertEquals(1, verifier.calls)
        assertFalse(fixture.coordinator.cancel(exportId))
    }

    @Test
    fun `运行期写盘空间不足映射为 EXPORT_NO_SPACE`() {
        createSession("session-a")
        chunk("session-a", 0)
        val fixture = Fixture(root, FakeEngine(failure = java.io.IOException("ENOSPC (No space left on device)")), FakeVerifier())
        val (result, _) = export(fixture, "session-a")
        assertEquals("EXPORT_NO_SPACE", errorCode(result))
    }

    @Test
    fun `同一时刻只允许一个导出`() {
        createSession("session-a")
        chunk("session-a", 0)
        val engine = FakeEngine(blockUntilCancel = true)
        val fixture = Fixture(root, engine, FakeVerifier())
        val firstId = UUID.randomUUID().toString()
        val latch = CountDownLatch(1)
        fixture.coordinator.export("session-a", firstId, false) { latch.countDown() }
        assertTrue(engine.started.await(5, TimeUnit.SECONDS))

        val busy = assertThrows(RecordingChannelException::class.java) {
            fixture.coordinator.export("session-a", UUID.randomUUID().toString(), false) { }
        }
        assertEquals("EXPORT_BUSY", busy.code)
        fixture.coordinator.cancel(firstId)
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        fixture.coordinator.dispose()
    }

    @Test
    fun `采集时间轴不连续时拒绝导出`() {
        createSession("session-a")
        chunk("session-a", 0, endMs = 3_000L)
        chunk("session-a", 1, startMs = 4_000L, endMs = 7_000L)
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        val (result, _) = export(fixture, "session-a")
        assertEquals("EXPORT_FAILED", errorCode(result))
        assertEquals(0, fixture.engine.calls)
    }

    @Test
    fun `非 UUID 导出标识被拒绝`() {
        val fixture = Fixture(root, FakeEngine(), FakeVerifier())
        assertThrows(IllegalArgumentException::class.java) {
            fixture.coordinator.export("session-a", "not-a-uuid", false) { }
        }
    }

    @Test
    fun `启动时清理上次遗留的临时产物`() {
        createSession("session-a")
        val outputDir = File(root, "exports").apply { mkdirs() }
        val stale = File(outputDir, "old.partial.m4a").apply { writeBytes(ByteArray(4)) }
        Fixture(root, FakeEngine(), FakeVerifier())
        assertFalse(stale.exists())
    }
}