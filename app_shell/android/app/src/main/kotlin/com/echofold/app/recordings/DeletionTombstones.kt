package com.echofold.app.recordings

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import java.io.File

/** 持久化删除意图：先落盘墓碑，再清理音频与索引；Dart 确认 Drift 删除后才清墓碑。 */
internal data class DeletionIntent(val sessionId: String, val deletedAtUtcMs: Long)

/**
 * 删除墓碑文件。
 *
 * 文件缺失视为没有待确认删除；文件损坏或 schema 未知时失败关闭——把损坏文件当成空列表会让
 * 未完成的删除意图静默消失，Flutter 侧就可能把会话当成仍然存在。
 */
internal class DeletionTombstones(private val file: File) {
    private val lock = Any()
    private var entries: List<DeletionIntent> = load()

    fun intents(): List<DeletionIntent> = synchronized(lock) { entries.toList() }

    fun sessionIds(): List<String> = intents().map { it.sessionId }

    /** 记录删除意图；同一会话重复记录幂等（保留最早时间）。 */
    fun add(sessionId: String, deletedAtUtcMs: Long) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        require(deletedAtUtcMs >= 0L) { "deletedAtUtcMs 不能为负数：$deletedAtUtcMs" }
        synchronized(lock) {
            if (entries.any { it.sessionId == sessionId }) return
            persist(entries + DeletionIntent(sessionId, deletedAtUtcMs))
        }
    }

    /** Dart 完成 Drift 删除后清除墓碑；返回是否真的清掉。 */
    fun remove(sessionId: String): Boolean = synchronized(lock) {
        val next = entries.filterNot { it.sessionId == sessionId }
        if (next.size == entries.size) return false
        persist(next)
        true
    }

    private fun persist(next: List<DeletionIntent>) {
        val payload =
            buildJsonObject {
                put("schema", JsonPrimitive(SCHEMA))
                put(
                    "deletions",
                    JsonArray(
                        next.map { intent ->
                            buildJsonObject {
                                put("sessionId", JsonPrimitive(intent.sessionId))
                                put("deletedAtUtcMs", JsonPrimitive(intent.deletedAtUtcMs))
                            }
                        },
                    ),
                )
            }.toString()
        entries = next
        AtomicTextFile.write(file, payload)
    }

    private fun load(): List<DeletionIntent> {
        val text = AtomicTextFile.read(file) ?: return emptyList()
        if (text.isBlank()) return emptyList()
        val root =
            try {
                Json.parseToJsonElement(text).jsonObject
            } catch (error: Exception) {
                throw IllegalStateException("删除墓碑文件不是合法 JSON：$file", error)
            }
        val schema = (root["schema"] as? JsonPrimitive)?.content
        require(schema == SCHEMA) { "删除墓碑 schema 不支持：$schema" }
        val decoded =
            root["deletions"]?.jsonArray?.map { element ->
                val obj = element.jsonObject
                val sessionId = (obj["sessionId"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw IllegalStateException("删除墓碑缺少 sessionId")
                val deletedAt = (obj["deletedAtUtcMs"] as? JsonPrimitive)?.longOrNull
                    ?: throw IllegalStateException("删除墓碑缺少 deletedAtUtcMs")
                DeletionIntent(sessionId, deletedAt)
            } ?: emptyList()
        require(decoded.map { it.sessionId }.distinct().size == decoded.size) { "删除墓碑存在重复会话" }
        return decoded
    }

    private companion object {
        const val SCHEMA = "echofold.recording-tombstones.v1"
    }
}