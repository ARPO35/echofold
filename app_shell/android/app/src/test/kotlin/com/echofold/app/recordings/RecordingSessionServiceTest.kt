package com.echofold.app.recordings

import com.echofold.capture.service.SessionAccessException
import com.echofold.core.chunk.ChunkPaths
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.chunk.ProbeReport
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
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File

/** 原生录音目录：DTO 只来自可信索引，删除先落墓碑，对账只在可证明可解码时补交 SEALED。 */
class RecordingSessionServiceTest {
    @TempDir lateinit var root: File

    private class FakeGate(var activeRecording: String? = null) : SessionAccessGate {
        var openDeletes = 0

        override val activeRecordingSessionId: String? get() = activeRecording

        override fun beginRead(sessionId: String): AutoCloseable = AutoCloseable { }

        override fun beginDelete(sessionId: String) {
            if (activeRecording == sessionId) throw SessionAccessException("SESSION_ACTIVE", "录音进行中")
            openDeletes++
        }

        override fun endDelete(sessionId: String) {
            openDeletes--
        }
    }

    private fun service(
        gate: SessionAccessGate = FakeGate(),
        probe: (String) -> ProbeReport = { ProbeReport.Unreadable("未提供") },
        hasActiveTask: (String) -> Boolean = { false },
    ): RecordingSessionService =
        RecordingSessionService(
            root,
            DeletionTombstones(File(root, "tombstones.json")),
            { path -> probe(path) },
            gate,
            hasActiveTask = hasActiveTask,
            clock = { 9_000L },
            mainPost = { it.run() },
        )

    private fun createSession(id: String, status: SessionStatus = SessionStatus.IDLE): RecordingSession {
        val session =
            RecordingSession(
                id = id,
                status = status,
                dispatchState = DispatchState.BLOCKED,
                createdAtUtcMs = 1_000L,
                modelId = null,
                modelVersion = null,
                installationId = null,
                asrConfigHash = null,
                activeChunkSeq = 0,
                clockAnchor = ClockAnchor(id, 1_000L, 1_000_000L, ClockQuality.DEVICE_BOOT_BASED),
            )
        FileSessionStore(File(root, "sessions.json")).create(session)
        return session
    }

    private fun chunkRepository() = FileChunkRepository(File(root, "chunks.json"))

    private fun sealedChunk(sessionId: String, seq: Int, fileBytes: Int = 64): AudioChunk {
        val repository = chunkRepository()
        val tempRelative = ChunkPaths.tempPath(sessionId, seq)
        File(root, tempRelative).apply {
            parentFile!!.mkdirs()
            writeBytes(ByteArray(8))
        }
        val placeholder = repository.allocatePlaceholder(sessionId, seq, tempRelative, 1_000L)
        val finalRelative = ChunkPaths.finalPathOf(tempRelative)
        File(root, finalRelative).writeBytes(ByteArray(fileBytes))
        val chunk =
            placeholder.copy(
                state = ChunkState.SEALED,
                finalPath = finalRelative,
                sealedAtUtcMs = 2_000L,
                captureStartedMonoNs = 0L,
                captureEndedMonoNs = 3_000_000_000L,
                capturedStartMs = seq * 3_000L,
                capturedEndMs = (seq + 1) * 3_000L,
                codec = "AAC-LC/aac",
                sampleRate = 16_000,
                bitRate = 192_000,
                durationMs = 3_000L,
                checksum = "c".repeat(64),
            )
        repository.update(chunk)
        return chunk
    }

    private fun unsealedChunk(sessionId: String, seq: Int, state: ChunkState = ChunkState.OPEN): AudioChunk {
        val repository = chunkRepository()
        val tempRelative = ChunkPaths.tempPath(sessionId, seq)
        File(root, tempRelative).apply {
            parentFile!!.mkdirs()
            writeBytes(ByteArray(16))
        }
        val placeholder = repository.allocatePlaceholder(sessionId, seq, tempRelative, 1_000L)
        val chunk = placeholder.copy(state = state, resourceEpoch = 1L)
        repository.update(chunk)
        return chunk
    }

    @Test
    fun `重识别任务持有时删除被拒绝且不写墓碑`() {
        createSession("session-a")
        val source = sealedChunk("session-a", 0)
        val error = assertThrows(RecordingChannelException::class.java) {
            service(hasActiveTask = { it == "session-a" }).delete("session-a")
        }
        assertEquals("SESSION_ACTIVE", error.code)
        assertTrue(File(root, source.finalPath!!).isFile)
        assertTrue(DeletionTombstones(File(root, "tombstones.json")).intents().isEmpty())
    }

    @Test
    fun `列表只暴露结构化字段且未封存块不给路径`() {
        createSession("session-a")
        val first = sealedChunk("session-a", 0)
        val second = sealedChunk("session-a", 1)
        createSession("session-b")
        val open = unsealedChunk("session-b", 0, ChunkState.OPEN)

        val listed = service().list()
        val sessions = listed["sessions"] as List<*>
        assertEquals(2, sessions.size)
        assertEquals(emptyList<String>(), listed["deletedSessionIds"])

        @Suppress("UNCHECKED_CAST")
        val firstSession = sessions.first { (it as Map<*, *>)["sessionId"] == "session-a" } as Map<String, Any?>
        assertEquals(SessionStatus.IDLE.name, firstSession["status"])
        assertEquals(1_000L, firstSession["createdAtUtcMs"])
        assertEquals(6_000L, firstSession["capturedMs"])
        val chunks = firstSession["chunks"] as List<*>
        assertEquals(2, chunks.size)
        @Suppress("UNCHECKED_CAST")
        val sealed = chunks.first() as Map<String, Any?>
        assertEquals(first.id, sealed["chunkId"])
        assertEquals(
            setOf("chunkId", "path", "state", "capturedStartMs", "capturedEndMs", "bytes", "checksum"),
            sealed.keys,
        )
        assertEquals(ChunkState.SEALED.name, sealed["state"])
        assertEquals(0L, sealed["capturedStartMs"])
        assertEquals(3_000L, sealed["capturedEndMs"])
        assertEquals(64L, sealed["bytes"])
        assertEquals(first.checksum, sealed["checksum"])
        assertEquals(File(root, first.finalPath!!).absolutePath, sealed["path"])
        assertEquals(second.id, (chunks[1] as Map<*, *>)["chunkId"])

        @Suppress("UNCHECKED_CAST")
        val openSession = sessions.first { (it as Map<*, *>)["sessionId"] == "session-b" } as Map<String, Any?>
        @Suppress("UNCHECKED_CAST")
        val openView = (openSession["chunks"] as List<*>).first() as Map<String, Any?>
        assertEquals(open.id, openView["chunkId"])
        assertNull(openView["path"])
        assertNull(openView["bytes"])
    }

    @Test
    fun `未知会话删除返回 SESSION_NOT_FOUND`() {
        val error = assertThrows(RecordingChannelException::class.java) { service().delete("missing") }
        assertEquals("SESSION_NOT_FOUND", error.code)
    }

    @Test
    fun `活动会话删除被拒绝且不写墓碑`() {
        createSession("session-a")
        sealedChunk("session-a", 0)
        val gate = FakeGate(activeRecording = "session-a")
        val error = assertThrows(RecordingChannelException::class.java) { service(gate).delete("session-a") }
        assertEquals("SESSION_ACTIVE", error.code)
        assertTrue(File(root, "sessions.json").isFile)
        assertEquals(0, gate.openDeletes)
        assertTrue(DeletionTombstones(File(root, "tombstones.json")).intents().isEmpty())
    }

    @Test
    fun `删除先落墓碑再清文件与索引，确认后墓碑消失`() {
        createSession("session-a")
        createSession("session-b")
        val target = sealedChunk("session-a", 0)
        val keep = sealedChunk("session-b", 0)
        val gate = FakeGate()
        val tuning = service(gate)

        val result = tuning.delete("session-a")
        assertEquals("session-a", result["sessionId"])
        assertEquals(9_000L, result["deletedAtUtcMs"])
        assertEquals(0, gate.openDeletes)
        assertFalse(File(root, target.finalPath!!).exists())
        assertFalse(File(root, "sessions/session-a").exists())
        assertNull(FileSessionStore(File(root, "sessions.json")).find("session-a"))
        assertTrue(chunkRepository().listBySession("session-a").isEmpty())
        // 其他会话完全不受影响。
        assertTrue(File(root, keep.finalPath!!).isFile)
        assertEquals(1, chunkRepository().listBySession("session-b").size)

        val tombstones = DeletionTombstones(File(root, "tombstones.json"))
        assertEquals(listOf("session-a"), tombstones.sessionIds())
        assertEquals(listOf("session-a"), (tuning.list()["deletedSessionIds"] as List<*>))
        assertEquals(mapOf("sessionId" to "session-a", "cleared" to true), tuning.ackDeletion("session-a"))
        assertEquals(emptyList<String>(), DeletionTombstones(File(root, "tombstones.json")).sessionIds())
        // 重复确认幂等。
        assertEquals(mapOf("sessionId" to "session-a", "cleared" to false), tuning.ackDeletion("session-a"))
    }

    @Test
    fun `清理中途失败时墓碑保留供重启重放`() {
        createSession("session-a")
        val repository = chunkRepository()
        val tempRelative = ChunkPaths.tempPath("session-a", 0)
        File(root, tempRelative).parentFile!!.mkdirs()
        val placeholder = repository.allocatePlaceholder("session-a", 0, tempRelative, 1_000L)
        // 越界路径让清理失败：墓碑必须先落盘，清理失败不能吞掉删除意图。
        repository.update(placeholder.copy(state = ChunkState.OPEN, finalPath = "../escape.m4a", resourceEpoch = 1))

        assertThrows(RecordingChannelException::class.java) { service().delete("session-a") }
        assertEquals(listOf("session-a"), DeletionTombstones(File(root, "tombstones.json")).sessionIds())
        assertTrue(File(root, "sessions/session-a").isDirectory || FileSessionStore(File(root, "sessions.json")).find("session-a") != null)
    }

    @Test
    fun `未完成墓碑在启动对账时收敛并清理索引`() {
        createSession("session-a")
        createSession("session-b")
        val target = sealedChunk("session-a", 0)
        val keep = sealedChunk("session-b", 0)
        DeletionTombstones(File(root, "tombstones.json")).add("session-a", 5_000L)

        val report = service().reconcile()
        assertEquals(listOf("session-a"), report["reconciledDeletions"])
        assertFalse(File(root, target.finalPath!!).exists())
        assertNull(FileSessionStore(File(root, "sessions.json")).find("session-a"))
        assertTrue(File(root, keep.finalPath!!).isFile)
        assertEquals(1, chunkRepository().listBySession("session-b").size)
        // 墓碑保留到 Dart 确认。
        assertEquals(listOf("session-a"), DeletionTombstones(File(root, "tombstones.json")).sessionIds())
    }

    @Test
    fun `对账只在探测完整时补交 SEALED，坏封存不发布`() {
        createSession("session-a")
        val broken = unsealedChunk("session-a", 0, ChunkState.SEAL_FAILED)
        val recoverable = unsealedChunk("session-a", 1, ChunkState.SEALING)
        val completeBytes = File(root, recoverable.tempPath).length()
        val probe: (String) -> ProbeReport = { path ->
            when {
                path.endsWith("chunk-1.partial.m4a") ->
                    ProbeReport.Complete(3_000L, completeBytes, "d".repeat(64))

                else -> ProbeReport.Unreadable("截断的容器头")
            }
        }

        val report = service(probe = probe).reconcile()
        assertEquals(listOf(recoverable.id), report["sealed"])
        assertEquals(listOf(broken.id), (report["corrupt"] as List<*>).map { (it as Map<*, *>)["chunkId"] })
        assertEquals(emptyList<Any?>(), report["recoverable"])

        val chunks = chunkRepository()
        val recovered = chunks.listBySession("session-a").first { it.id == recoverable.id }
        assertEquals(ChunkState.SEALED, recovered.state)
        assertEquals("d".repeat(64), recovered.checksum)
        assertEquals(ChunkPaths.finalPathOf(recoverable.tempPath), recovered.finalPath)
        assertTrue(File(root, recovered.finalPath!!).isFile)
        assertFalse(File(root, recoverable.tempPath).exists())
        val corrupt = chunks.listBySession("session-a").first { it.id == broken.id }
        assertEquals(ChunkState.CORRUPT, corrupt.state)
        assertEquals("UNREADABLE_CONTAINER", corrupt.failureStage)
    }

    @Test
    fun `可解码前缀标为 RECOVERABLE 并保留损失区间`() {
        createSession("session-a")
        val partial = unsealedChunk("session-a", 0, ChunkState.SEALING)
        val probe: (String) -> ProbeReport = { ProbeReport.Partial(1_234L, File(root, partial.tempPath).length()) }

        val report = service(probe = probe).reconcile()
        val entries = report["recoverable"] as List<*>
        assertEquals(1, entries.size)
        @Suppress("UNCHECKED_CAST")
        val entry = entries.first() as Map<String, Any?>
        assertEquals(partial.id, entry["chunkId"])
        assertEquals(1_220L, entry["decodableEndMs"])
        assertEquals(ChunkState.RECOVERABLE, chunkRepository().findById(partial.id)?.state)
    }

    @Test
    fun `崩溃遗留的录音中会话标为 FAILED 但保留音频`() {
        createSession("session-a", SessionStatus.RECORDING)
        createSession("session-b", SessionStatus.LOW_STORAGE_PAUSED)
        val chunk = sealedChunk("session-a", 0)

        val report = service().reconcile()
        assertEquals(listOf("session-a"), report["failedSessions"])
        val sessions = FileSessionStore(File(root, "sessions.json"))
        assertEquals(SessionStatus.FAILED, sessions.find("session-a")?.status)
        assertEquals(DispatchState.BLOCKED, sessions.find("session-a")?.dispatchState)
        assertEquals(SessionStatus.LOW_STORAGE_PAUSED, sessions.find("session-b")?.status)
        assertTrue(File(root, chunk.finalPath!!).isFile)
    }

    @Test
    fun `活动录音时对账跳过且不改写任何索引`() {
        createSession("session-a", SessionStatus.RECORDING)
        val gate = FakeGate(activeRecording = "session-a")
        val report = service(gate).reconcile()
        assertEquals("skipped", report["state"])
        assertEquals("recording_active", report["reason"])
        assertEquals(SessionStatus.RECORDING, FileSessionStore(File(root, "sessions.json")).find("session-a")?.status)
    }
}

private fun FileChunkRepository.findById(chunkId: String): AudioChunk? =
    listAll().firstOrNull { it.id == chunkId }