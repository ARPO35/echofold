package com.echofold.core.model

import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * 文件仓储 JSON 字段读取与原子写入的共享助手。
 *
 * 异常类型保持 IllegalStateException；错误文案通过 [label]
 * 区分“会话仓储”与“块仓储”，调用方包装函数保持原有签名与文案。
 */
internal fun JsonObject.storeString(key: String, label: String): String {
    val primitive = this[key] as? JsonPrimitive ?: throw IllegalStateException("${label}缺少 $key")
    if (!primitive.isString) throw IllegalStateException("$label $key 必须是字符串")
    return primitive.content
}

internal fun JsonObject.storeOptionalString(key: String, label: String): String? {
    val element = this[key] ?: return null
    if (element is JsonNull) return null
    val primitive = element as? JsonPrimitive ?: throw IllegalStateException("$label $key 必须是字符串")
    if (!primitive.isString) throw IllegalStateException("$label $key 必须是字符串")
    return primitive.content
}

internal fun JsonObject.storeOptionalLong(
    key: String,
    label: String,
    nullAsMissing: Boolean = true,
): Long? {
    val element = this[key] ?: return null
    if (nullAsMissing && element is JsonNull) return null
    val primitive = element as? JsonPrimitive ?: throw IllegalStateException("$label $key 必须是数字")
    if (!primitive.isString) {
        return primitive.longOrNull ?: throw IllegalStateException("$label $key 必须是整数")
    }
    return primitive.content.toLongOrNull() ?: throw IllegalStateException("$label $key 必须是整数")
}

internal fun JsonObject.storeLong(key: String, label: String): Long =
    this.storeOptionalLong(key, label) ?: throw IllegalStateException("${label}缺少 $key")

internal fun JsonObject.storeInt(key: String, label: String): Int {
    val value = this.storeLong(key, label)
    if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw IllegalStateException("$label $key 超出 Int 范围：$value")
    return value.toInt()
}

internal fun JsonObject.storeOptionalInt(key: String, label: String): Int? {
    val value = this.storeOptionalLong(key, label) ?: return null
    if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw IllegalStateException("$label $key 超出 Int 范围：$value")
    return value.toInt()
}

internal fun JsonObjectBuilder.storePutNullable(key: String, value: Any?) {
    if (value == null) {
        put(key, JsonNull)
    } else if (value is Long) {
        put(key, JsonPrimitive(value))
    } else if (value is Int) {
        put(key, JsonPrimitive(value))
    } else if (value is String) {
        put(key, JsonPrimitive(value))
    } else {
        put(key, JsonPrimitive(value.toString()))
    }
}

/** 写临时文件 → fsync → 原子改名；失败时清理临时文件。 */
internal fun writeJsonAtomically(file: File, payload: String, label: String) {
    val parent = file.absoluteFile.parentFile ?: throw IOException("无法确定${label}父目录：$file")
    if (!parent.isDirectory && !parent.mkdirs() && !parent.isDirectory) {
        throw IOException("无法创建${label}目录：$parent")
    }
    val temp = File(parent, "${file.name}.tmp-${System.nanoTime()}")
    try {
        FileOutputStream(temp).use { stream ->
            stream.write(payload.toByteArray(Charsets.UTF_8))
            stream.flush()
            stream.fd.sync()
        }
        moveAtomically(temp, file)
    } finally {
        if (temp.exists()) temp.delete()
    }
}

internal fun moveAtomically(source: File, target: File) {
    try {
        Files.move(
            source.toPath(),
            target.toPath(),
            StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING,
        )
    } catch (_: AtomicMoveNotSupportedException) {
        Files.move(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
    }
}
