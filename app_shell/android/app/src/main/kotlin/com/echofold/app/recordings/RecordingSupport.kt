package com.echofold.app.recordings

import com.echofold.asr.internal.AtomicFiles
import com.echofold.capture.service.SessionAccess
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import java.io.File
import java.io.FileOutputStream
import java.util.UUID

/** 录音目录通道的稳定错误：`code` 原样作为 `PlatformException.code` 返回 Flutter。 */
internal class RecordingChannelException(val code: String, message: String, cause: Throwable? = null) :
    Exception(message, cause)

internal fun isUuid(value: String?): Boolean =
    try {
        value != null && UUID.fromString(value).toString().equals(value, true)
    } catch (_: IllegalArgumentException) {
        false
    }

/** 解析持久化 JSON 根对象并校验 schema；异常类型/消息由调用方保留。 */
internal fun parseJsonRootWithSchema(
    text: String,
    schema: String,
    onInvalidJson: (Exception) -> Nothing,
    onSchemaMismatch: (String?) -> Nothing,
): JsonObject {
    val root = try {
        Json.parseToJsonElement(text).jsonObject
    } catch (error: Exception) {
        onInvalidJson(error)
    }
    val actualSchema = (root["schema"] as? JsonPrimitive)?.content
    if (actualSchema != schema) onSchemaMismatch(actualSchema)
    return root
}

/** 录音根目录内的相对路径解析；索引里的路径必须解析回根目录，拒绝越界。 */
internal object RecordingPaths {
    fun resolve(root: File, relative: String): File {
        require(relative.isNotBlank()) { "音频路径不能为空白字符串" }
        val canonicalRoot = root.canonicalFile
        val file = File(canonicalRoot, relative).canonicalFile
        require(file.path.startsWith(canonicalRoot.path + File.separator)) { "音频路径不在录音目录内：$relative" }
        return file
    }

    fun fileInfo(root: File, relative: String): Pair<String, Long>? {
        val file = resolve(root, relative)
        return if (file.isFile) file.absolutePath to file.length() else null
    }
}

/** 索引/墓碑的原子文本写入：临时文件 + fsync + 同目录原子改名。 */
internal object AtomicTextFile {
    fun read(file: File): String? = if (file.isFile) file.readText(Charsets.UTF_8) else null

    fun write(file: File, text: String) {
        val parent = file.absoluteFile.parentFile ?: throw IllegalStateException("无法确定文件父目录：$file")
        if (!parent.isDirectory && !parent.mkdirs() && !parent.isDirectory) {
            throw IllegalStateException("无法创建目录：$parent")
        }
        val temp = File(parent, "${file.name}.tmp-${System.nanoTime()}")
        try {
            FileOutputStream(temp).use { stream ->
                stream.write(text.toByteArray(Charsets.UTF_8))
                stream.flush()
                stream.fd.sync()
            }
            AtomicFiles.moveAtomically(temp, file, replaceExisting = true)
        } finally {
            if (temp.exists()) temp.delete()
        }
    }
}

/**
 * 直接从持久化 JSON 索引删除条目，只删除匹配数组元素，其他键原样保留。
 * schema 必须与已知版本一致，损坏或未知索引直接失败而不是当成空索引。
 */
internal object RecordingIndexFiles {
    const val SESSIONS_SCHEMA = "echofold.sessions.v1"
    const val CHUNKS_SCHEMA = "echofold.audio-chunks.v1"

    fun removeEntries(file: File, schema: String, arrayKey: String, matches: (JsonObject) -> Boolean): Int {
        val text = AtomicTextFile.read(file) ?: return 0
        if (text.isBlank()) return 0
        val root = parseJsonRootWithSchema(
            text = text,
            schema = schema,
            onInvalidJson = { throw it },
            onSchemaMismatch = { actual -> throw IllegalStateException("录音索引 schema 不支持：$actual") },
        )
        val array = root[arrayKey]?.jsonArray ?: return 0
        val kept = array.filterNot { element ->
            val entry = element as? JsonObject ?: throw IllegalStateException("录音索引条目必须是对象")
            matches(entry)
        }
        if (kept.size == array.size) return 0
        val updated = JsonObject(root.toMutableMap().also { it[arrayKey] = JsonArray(kept) })
        AtomicTextFile.write(file, updated.toString())
        return array.size - kept.size
    }
}

/** 录音会话、播放/导出与删除的互斥闸门；生产实现委托给采集模块的进程内锁。 */
internal interface SessionAccessGate {
    val activeRecordingSessionId: String?
    fun beginRead(sessionId: String): AutoCloseable
    fun beginDelete(sessionId: String)
    fun endDelete(sessionId: String)
}

internal object CaptureSessionAccess : SessionAccessGate {
    override val activeRecordingSessionId: String? get() = SessionAccess.activeRecordingSessionId()
    override fun beginRead(sessionId: String): AutoCloseable = SessionAccess.beginRead(sessionId)
    override fun beginDelete(sessionId: String) = SessionAccess.beginDelete(sessionId)
    override fun endDelete(sessionId: String) = SessionAccess.endDelete(sessionId)
}
