package com.echofold.app.recordings

import com.echofold.capture.service.SessionAccessException
import com.echofold.core.chunk.FileChunkRepository
import com.echofold.core.model.AudioChunk
import com.echofold.core.model.ChunkState
import com.echofold.core.session.FileSessionStore
import java.io.File
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/** 一个块的持久化编码参数，用于判断能否无重编码转封装。 */
internal data class ExportFormat(val codec: String?, val sampleRate: Int?, val bitRate: Int?)

internal data class ExportInput(val chunkId: String, val file: File, val capturedStartMs: Long, val capturedEndMs: Long)

/** 有序输入与是否重编码的完整导出计划。 */
internal data class AudioExportPlan(val sessionId: String, val inputs: List<ExportInput>, val reencode: Boolean)

/** 引擎实际报告的产物参数（来自 Media3 `ExportResult`）。 */
internal data class ExportProduct(val path: String, val durationMs: Long, val codec: String, val bitRate: Int, val sampleRate: Int)

/** 引擎在取消请求后抛出；协调器据此返回 `EXPORT_CANCELLED`。 */
internal class ExportCancelledException : Exception("音频导出已取消")

/** 会话音频合并引擎；生产实现用 Media3 Transformer，测试用 fake。 */
internal interface AudioExportEngine {
    /**
     * 把 [plan] 的块按顺序合并写入 [target]（同目录临时文件）。
     *
     * [checkCancelled] 在等待期间轮询；取消必须尽快停止并抛出 [ExportCancelledException]。
     */
    fun export(plan: AudioExportPlan, target: File, checkCancelled: () -> Boolean): ExportProduct
}

/** 产物校验：确认容器可解码且时长与有效音频一致；返回实际时长。 */
internal interface ExportProductVerifier {
    fun verify(file: File, expectedDurationMs: Long): Long
}

/**
 * 单工会话音频导出。
 *
 * 只接受全部块都已 `SEALED` 且采集时间轴连续的会话；格式一致时走无重编码转封装，
 * 不一致时只有 `allowReencode=true` 才重编码。产物先写同目录临时文件，校验通过后原子改名；
 * 取消、失败、空间不足都不留下成功产物，也不修改任何源块。
 */
internal class AudioExportCoordinator(
    private val root: File,
    private val outputDir: File,
    private val engine: AudioExportEngine,
    private val verifier: ExportProductVerifier,
    private val access: SessionAccessGate,
    private val mainPost: (Runnable) -> Unit,
    private val spaceAvailable: (File) -> Long = { it.usableSpace },
) {
    private class RunningExport(val exportId: String) {
        val cancelled = AtomicBoolean(false)
    }

    private val lock = Any()
    private var running: RunningExport? = null

    @Volatile private var disposed = false

    private val worker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-export").apply { isDaemon = true }
    }

    init {
        check(outputDir.isDirectory || outputDir.mkdirs()) { "无法创建导出目录：$outputDir" }
        // 上次进程被杀死遗留的临时产物不得冒充成功文件。
        outputDir.listFiles { file -> file.isFile && file.name.endsWith(PARTIAL_SUFFIX) }?.forEach { it.delete() }
    }

    /**
     * 开始一次导出；同一时刻只允许一个导出。
     *
     * @throws RecordingChannelException `EXPORT_BUSY`：已有导出在跑
     */
    fun export(sessionId: String, exportId: String, allowReencode: Boolean, deliver: (Result<Map<String, Any?>>) -> Unit) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        require(isUuid(exportId)) { "exportId 必须是 UUID：$exportId" }
        val handle = RunningExport(exportId)
        synchronized(lock) {
            if (disposed) throw RecordingChannelException("EXPORT_BUSY", "导出通道已关闭")
            if (running != null) throw RecordingChannelException("EXPORT_BUSY", "已有导出正在进行")
            running = handle
        }
        try {
            worker.execute {
                val outcome = runCatching { runExport(sessionId, handle, allowReencode) }
                synchronized(lock) { if (running === handle) running = null }
                if (!disposed) mainPost { deliver(outcome) }
            }
        } catch (error: RejectedExecutionException) {
            synchronized(lock) { if (running === handle) running = null }
            throw RecordingChannelException("EXPORT_BUSY", "导出队列不可用", error)
        }
    }

    /** 请求取消；真正的清理由导出线程在 finally 完成。 */
    fun cancel(exportId: String): Boolean {
        val handle = synchronized(lock) { running?.takeIf { it.exportId == exportId } } ?: return false
        handle.cancelled.set(true)
        return true
    }

    /** Activity 销毁：取消在途导出并停止接收结果；已完成产物保留给系统保存流程。 */
    fun dispose() {
        disposed = true
        synchronized(lock) { running?.cancelled?.set(true) }
        worker.shutdown()
    }

    private fun runExport(sessionId: String, handle: RunningExport, allowReencode: Boolean): Map<String, Any?> {
        FileSessionStore(File(root, "sessions.json")).find(sessionId)
            ?: throw RecordingChannelException("SESSION_NOT_FOUND", "未知录音会话：$sessionId")
        val lease =
            try {
                access.beginRead(sessionId)
            } catch (error: SessionAccessException) {
                throw RecordingChannelException(error.code, error.message ?: "会话正在录音，不能导出", error)
            }
        var temp: File? = null
        try {
            val chunks = FileChunkRepository(File(root, "chunks.json")).listBySession(sessionId).sortedBy { it.chunkSeq }
            val inputs = sealedInputs(chunks)
            val formats = chunks.map { ExportFormat(it.codec, it.sampleRate, it.bitRate) }
            val identical = formats.distinct().size == 1 && formats.first().complete()
            if (!identical && !allowReencode) {
                throw RecordingChannelException("REENCODE_REQUIRED", "音频块格式不一致，需要确认重新编码；拒绝静默降质")
            }
            val expectedDurationMs = inputs.last().capturedEndMs - inputs.first().capturedStartMs
            val sourceBytes = inputs.sumOf { it.file.length() }
            val neededBytes = sourceBytes + sourceBytes / 5 + 1024 * 1024
            if (spaceAvailable(outputDir) < neededBytes) {
                throw RecordingChannelException("EXPORT_NO_SPACE", "存储空间不足，无法导出：需要约 $neededBytes 字节")
            }
            val target = File(outputDir, "${handle.exportId}.m4a")
            val partial = File(outputDir, "${handle.exportId}$PARTIAL_SUFFIX")
            if (partial.exists() && !partial.delete()) {
                throw RecordingChannelException("EXPORT_FAILED", "无法清理旧临时产物：${partial.name}")
            }
            temp = partial
            val plan = AudioExportPlan(sessionId, inputs, reencode = !identical)
            val product =
                try {
                    engine.export(plan, partial) { handle.cancelled.get() }
                } catch (error: ExportCancelledException) {
                    throw RecordingChannelException("EXPORT_CANCELLED", "音频导出已取消", error)
                }
            if (handle.cancelled.get()) throw RecordingChannelException("EXPORT_CANCELLED", "音频导出已取消")
            val durationMs = verifier.verify(partial, expectedDurationMs)
            moveAtomically(partial, target)
            temp = null
            return mapOf(
                "path" to target.absolutePath,
                "durationMs" to durationMs,
                "codec" to product.codec,
                "bitRate" to product.bitRate,
                "sampleRate" to product.sampleRate,
            )
        } catch (error: RecordingChannelException) {
            throw error
        } catch (error: Exception) {
            throw mapFailure(error)
        } finally {
            temp?.let { file -> runCatching { if (file.exists()) file.delete() } }
            lease.close()
        }
    }

    private fun sealedInputs(chunks: List<AudioChunk>): List<ExportInput> {
        if (chunks.isEmpty()) throw RecordingChannelException("EXPORT_FAILED", "会话没有可导出的音频块")
        val unsealed = chunks.filter { it.state != ChunkState.SEALED }
        if (unsealed.isNotEmpty()) {
            throw RecordingChannelException(
                "EXPORT_FAILED",
                "存在未完成封存的音频块，已拒绝导出：${unsealed.map { "${it.chunkSeq}:${it.state}" }}",
            )
        }
        var previousEnd: Long? = null
        return chunks.map { chunk ->
            val start = chunk.capturedStartMs ?: throw RecordingChannelException("EXPORT_FAILED", "音频块缺少采集起点：${chunk.id}")
            val end = chunk.capturedEndMs ?: throw RecordingChannelException("EXPORT_FAILED", "音频块缺少采集终点：${chunk.id}")
            require(end > start) { "音频块采集区间非法：${chunk.id}" }
            previousEnd?.let { expected ->
                if (start != expected) {
                    throw RecordingChannelException("EXPORT_FAILED", "音频块时间轴不连续（期望 ${expected}ms，实际 ${start}ms）；不插入暂停静音")
                }
            }
            previousEnd = end
            val relative = chunk.finalPath
                ?: throw RecordingChannelException("EXPORT_FAILED", "密封块缺少最终路径：${chunk.id}")
            val file = RecordingPaths.resolve(root, relative)
            if (!file.isFile) throw RecordingChannelException("EXPORT_FAILED", "密封音频文件缺失：${chunk.id}")
            ExportInput(chunk.id, file, start, end)
        }
    }

    private fun mapFailure(error: Exception): RecordingChannelException {
        val message = error.message ?: error.javaClass.simpleName
        val chain = generateSequence<Throwable>(error) { it.cause }.joinToString(" | ") { it.message ?: it.javaClass.simpleName }
        return when {
            error is ExportCancelledException -> RecordingChannelException("EXPORT_CANCELLED", "音频导出已取消", error)
            chain.contains("ENOSPC", ignoreCase = true) || chain.contains("No space left", ignoreCase = true) ->
                RecordingChannelException("EXPORT_NO_SPACE", "存储空间不足，导出失败：$message", error)

            else -> RecordingChannelException("EXPORT_FAILED", "音频导出失败：$message", error)
        }
    }

    private fun moveAtomically(source: File, target: File) {
        try {
            Files.move(
                source.toPath(), target.toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }

    private fun ExportFormat.complete(): Boolean = codec != null && sampleRate != null && bitRate != null

    private fun isUuid(value: String): Boolean =
        try {
            UUID.fromString(value).toString().equals(value, true)
        } catch (_: IllegalArgumentException) {
            false
        }

    private companion object {
        const val PARTIAL_SUFFIX = ".partial.m4a"
    }
}