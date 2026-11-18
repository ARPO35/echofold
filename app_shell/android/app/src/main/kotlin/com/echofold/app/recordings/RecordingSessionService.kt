package com.echofold.app.recordings

import android.os.Handler
import android.os.Looper
import com.echofold.capture.encoder.RecordingChunkFiles
import com.echofold.capture.service.SessionAccessException
import com.echofold.core.chunk.ChunkContainerProbe
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.chunk.RecoveryScanner
import com.echofold.core.chunk.RecoveryVerdict
import com.echofold.core.chunk.ChunkFileSystem
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState
import com.echofold.core.model.DispatchState
import com.echofold.core.model.SessionStatus
import com.echofold.core.session.FileSessionStore
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * 原生录音目录的唯一读取/删除入口。
 *
 * `FileSessionStore` / `FileChunkRepository` 仍是录音权威：本类只按它们的行生成 DTO、按可信索引
 * 解析路径，不接收 Flutter 传入的路径。删除先持久化墓碑再清理文件与索引；启动对账重放未完成
 * 墓碑，并用容器探测把可证明完整的块补交 `SEALED`、把部分可解码块标为 `RECOVERABLE`。
 */
internal class RecordingSessionService(
    private val root: File,
    private val tombstones: DeletionTombstones,
    private val probe: ChunkContainerProbe,
    private val access: SessionAccessGate,
    private val hasActiveTask: (String) -> Boolean = { false },
    private val clock: () -> Long = System::currentTimeMillis,
    private val mainPost: (Runnable) -> Unit = { runnable -> Handler(Looper.getMainLooper()).post(runnable) },
    private val fileSystem: ChunkFileSystem = RecordingChunkFiles(root),
) {
    private val sessionsFile = File(root, "sessions.json")
    private val chunksFile = File(root, "chunks.json")
    private val worker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-recordings").apply { isDaemon = true }
    }

    /** 结构化会话列表 + 尚未被 Flutter 确认的墓碑会话。 */
    fun list(): Map<String, Any?> {
        val sessions = FileSessionStore(sessionsFile)
        val chunks = FileChunkRepository(chunksFile)
        val bySession = chunks.listAll().groupBy { it.sessionId }
        return mapOf(
            "sessions" to
                sessions.list().map { session ->
                    val rows = bySession[session.id].orEmpty().sortedBy { it.chunkSeq }
                    mapOf(
                        "sessionId" to session.id,
                        "status" to session.status.name,
                        "createdAtUtcMs" to session.createdAtUtcMs,
                        "capturedMs" to (rows.mapNotNull { it.capturedEndMs }.maxOrNull() ?: 0L),
                        "chunks" to rows.map { chunkView(it) },
                    )
                },
            "deletedSessionIds" to tombstones.sessionIds(),
        )
    }

    /**
     * 删除会话：只接受可信索引中的 ID，且与录音/播放/导出互斥。
     *
     * 顺序固定为「墓碑落盘 → 清理音频文件 → 清理索引」，任一步崩溃都可按墓碑重做。
     */
    fun delete(sessionId: String): Map<String, Any?> {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        val session = FileSessionStore(sessionsFile).find(sessionId)
            ?: throw RecordingChannelException("SESSION_NOT_FOUND", "未知录音会话：$sessionId")
        if (hasActiveTask(sessionId)) {
            throw RecordingChannelException("SESSION_ACTIVE", "该会话仍有重识别任务在读取音频，不能删除：$sessionId")
        }
        try {
            access.beginDelete(sessionId)
        } catch (error: SessionAccessException) {
            throw RecordingChannelException(error.code, error.message ?: "会话正在使用", error)
        }
        try {
            val deletedAtUtcMs = clock()
            tombstones.add(sessionId, deletedAtUtcMs)
            cleanup(session.id)
            return mapOf("sessionId" to sessionId, "deletedAtUtcMs" to deletedAtUtcMs)
        } catch (error: RecordingChannelException) {
            throw error
        } catch (error: Exception) {
            throw RecordingChannelException("RECORDINGS_UNAVAILABLE", "清理录音失败：${error.message}", error)
        } finally {
            access.endDelete(sessionId)
        }
    }

    /** Dart 在 Drift 删除事务成功后确认清墓碑；重复确认幂等。 */
    fun ackDeletion(sessionId: String): Map<String, Any?> {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        return mapOf("sessionId" to sessionId, "cleared" to tombstones.remove(sessionId))
    }

    /**
     * 启动对账：重放未完成删除意图，再扫描非 `SEALED` 块。
     *
     * 探测到完整容器才补交 `SEALED`；只有前缀可解码的标 `RECOVERABLE` 并保留量化损失；
     * 不可证明的标 `CORRUPT`。崩溃遗留的录音/暂停/停止中会话标为 `FAILED`，保留已有音频证据，
     * 不自动恢复麦克风。
     */
    fun reconcile(): Map<String, Any?> {
        access.activeRecordingSessionId?.let { active ->
            return mapOf("state" to "skipped", "reason" to "recording_active", "sessionId" to active)
        }
        val reconciledDeletions = mutableListOf<String>()
        val deletionFailures = mutableListOf<Map<String, Any?>>()
        for (intent in tombstones.intents()) {
            if (hasActiveTask(intent.sessionId)) {
                deletionFailures += mapOf("sessionId" to intent.sessionId, "message" to "重识别任务仍在读取该会话音频")
                continue
            }
            try {
                cleanup(intent.sessionId)
                reconciledDeletions += intent.sessionId
            } catch (error: Exception) {
                deletionFailures += mapOf("sessionId" to intent.sessionId, "message" to (error.message ?: "删除失败"))
            }
        }

        val sessions = FileSessionStore(sessionsFile)
        val chunks = FileChunkRepository(chunksFile)
        val scanner = RecoveryScanner(fileSystem, probe, clock)
        val sealed = mutableListOf<String>()
        val recoverable = mutableListOf<Map<String, Any?>>()
        val corrupt = mutableListOf<Map<String, Any?>>()
        val renameFailures = mutableListOf<Map<String, Any?>>()
        for (chunk in chunks.listAll()) {
            if (chunk.state == ChunkState.SEALED || chunk.state == ChunkState.CORRUPT) continue
            val verdict = scanner.scan(chunk)
            when (verdict) {
                is RecoveryVerdict.Sealed -> {
                    if (verdict.needsCommit) {
                        val sealedChunk = verdict.chunk
                        val target = sealedChunk.finalPath
                        try {
                            if (target != null && !fileSystem.exists(target) && fileSystem.exists(chunk.tempPath)) {
                                // 探测通过后必须真的把临时文件原子改名，才能提交带最终路径的 SEALED。
                                fileSystem.renameAtomically(chunk.tempPath, target)
                            }
                            chunks.update(sealedChunk)
                            sealed += sealedChunk.id
                        } catch (error: Exception) {
                            chunks.update(chunk.copy(state = ChunkState.SEAL_FAILED, failureStage = "RECOVERY_RENAME_FAILED"))
                            renameFailures += mapOf("chunkId" to chunk.id, "message" to (error.message ?: "恢复改名失败"))
                        }
                    } else {
                        sealed += verdict.chunk.id
                    }
                }

                is RecoveryVerdict.Recoverable -> {
                    if (verdict.chunk != chunk) chunks.update(verdict.chunk)
                    recoverable +=
                        mapOf(
                            "chunkId" to verdict.chunk.id,
                            "decodableEndMs" to verdict.boundary.decodableEndMs,
                            "lossMs" to verdict.boundary.lossMs,
                        )
                }

                is RecoveryVerdict.Corrupt -> {
                    chunks.update(verdict.chunk.copy(failureStage = verdict.reason.name))
                    corrupt += mapOf("chunkId" to verdict.chunk.id, "reason" to verdict.reason.name)
                }
            }
        }

        val failedSessions = mutableListOf<String>()
        for (session in sessions.list()) {
            if (session.status in TRANSIENT_STATUSES) {
                sessions.updateState(session.id, SessionStatus.FAILED, DispatchState.BLOCKED)
                failedSessions += session.id
            }
        }

        return mapOf(
            "state" to "completed",
            "sealed" to sealed,
            "recoverable" to recoverable,
            "corrupt" to corrupt,
            "failedSessions" to failedSessions,
            "reconciledDeletions" to reconciledDeletions,
            "deletionFailures" to deletionFailures,
            "renameFailures" to renameFailures,
        )
    }

    /** 在单一后台线程执行会改写索引的操作，结果回主线程；Activity 重建不阻塞 UI。 */
    fun <T> submit(block: () -> T, deliver: (Result<T>) -> Unit) {
        try {
            worker.execute {
                val outcome = runCatching(block)
                mainPost { deliver(outcome) }
            }
        } catch (error: RejectedExecutionException) {
            throw RecordingChannelException("RECORDINGS_UNAVAILABLE", "录音目录通道已关闭", error)
        }
    }

    /** Activity 销毁时停止后台线程；服务仍持有录音权威，不清理任何录音数据。 */
    fun dispose() {
        worker.shutdown()
    }

    private fun chunkView(chunk: AudioChunk): Map<String, Any?> {
        // 只有已封存且文件仍存在的块才给出路径；其余状态不给可播放路径。
        val sealedPath =
            chunk.finalPath?.takeIf { chunk.state == ChunkState.SEALED }?.let { relative ->
                runCatching { RecordingPaths.fileInfo(root, relative) }.getOrNull()
            }
        return mapOf(
            "chunkId" to chunk.id,
            "path" to sealedPath?.first,
            "state" to chunk.state.name,
            "capturedStartMs" to chunk.capturedStartMs,
            "capturedEndMs" to chunk.capturedEndMs,
            "bytes" to sealedPath?.second,
            "checksum" to chunk.checksum,
        )
    }

    private fun cleanup(sessionId: String) {
        val chunks = FileChunkRepository(chunksFile)
        for (row in chunks.listBySession(sessionId)) {
            for (relative in listOfNotNull(row.finalPath, row.tempPath)) {
                val file = RecordingPaths.resolve(root, relative)
                if (file.isFile && !file.delete() && file.exists()) {
                    throw IllegalStateException("无法删除音频文件：${file.name}")
                }
            }
        }
        val sessionDir = RecordingPaths.resolve(root, "sessions/$sessionId")
        if (sessionDir.isDirectory && !sessionDir.deleteRecursively() && sessionDir.exists()) {
            throw IllegalStateException("无法删除会话目录：$sessionId")
        }
        val reserve = RecordingPaths.resolve(root, "reserves/$sessionId.reserve")
        if (reserve.isFile && !reserve.delete() && reserve.exists()) {
            throw IllegalStateException("无法删除空间预留文件：$sessionId")
        }
        RecordingIndexFiles.removeEntries(chunksFile, RecordingIndexFiles.CHUNKS_SCHEMA, "chunks") { entry ->
            (entry["sessionId"] as? kotlinx.serialization.json.JsonPrimitive)?.content == sessionId
        }
        RecordingIndexFiles.removeEntries(sessionsFile, RecordingIndexFiles.SESSIONS_SCHEMA, "sessions") { entry ->
            (entry["id"] as? kotlinx.serialization.json.JsonPrimitive)?.content == sessionId
        }
    }

    private companion object {
        val TRANSIENT_STATUSES = setOf(SessionStatus.RECORDING, SessionStatus.PAUSED, SessionStatus.STOPPING)
    }
}