package com.echofold.asr.repository

import com.echofold.asr.internal.AtomicFiles
import com.echofold.asr.internal.asRequiredJsonString
import com.echofold.asr.model.ManifestJson
import com.echofold.asr.model.ModelManifest
import com.echofold.asr.model.ModelSource
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import java.io.File

/**
 * 安装目录内的清单快照（`echofold-model.json`），用于引擎初始化时交叉核对
 * [com.echofold.core.asr.engine.ModelRef] 的身份；安装器在原子改名之前写入。
 */
data class ModelSnapshot(
    val installationId: String,
    val manifest: ModelManifest,
    val source: ModelSource,
    val userConfirmed: Boolean,
    val installedAtUtcMs: Long,
) {
    fun toInstalledModel(directory: File): InstalledModel = InstalledModel(
        installationId = installationId,
        manifest = manifest,
        source = source,
        userConfirmed = userConfirmed,
        installedAtUtcMs = installedAtUtcMs,
        directoryPath = directory.absolutePath,
        state = InstallationState.ACTIVE,
    )
}

/** 清单快照读写。 */
object ModelSnapshotJson {
    const val FILE_NAME = "echofold-model.json"

    private const val SCHEMA = "echofold.model-snapshot.v1"

    fun write(directory: File, snapshot: ModelSnapshot) {
        require(directory.isDirectory) { "安装目录不存在：$directory" }
        val root = buildJsonObject {
            put("schema", JsonPrimitive(SCHEMA))
            put("installationId", JsonPrimitive(snapshot.installationId))
            put("source", JsonPrimitive(snapshot.source.name))
            put("userConfirmed", JsonPrimitive(snapshot.userConfirmed))
            put("installedAtUtcMs", JsonPrimitive(snapshot.installedAtUtcMs))
            put("manifest", ManifestJson.toJsonObject(snapshot.manifest))
        }
        AtomicFiles.writeText(File(directory, FILE_NAME), root.toString())
    }

    /** 读取快照；文件不存在返回 `null`，损坏时抛 [IllegalStateException]。 */
    fun read(directory: File): ModelSnapshot? {
        val file = File(directory, FILE_NAME)
        if (!file.isFile) return null
        val root = try {
            Json.parseToJsonElement(file.readText(Charsets.UTF_8)).jsonObject
        } catch (e: Exception) {
            throw IllegalStateException("模型清单快照不是合法 JSON：$file", e)
        }
        val installationId = stringValue(root["installationId"], "installationId")
        val sourceName = stringValue(root["source"], "source")
        val source = ModelSource.entries.firstOrNull { it.name == sourceName }
            ?: throw IllegalStateException("模型清单快照 source 非法：$file")
        val userConfirmed = (root["userConfirmed"] as? JsonPrimitive)?.booleanOrNull ?: false
        val installedAt = (root["installedAtUtcMs"] as? JsonPrimitive)?.longOrNull
            ?: throw IllegalStateException("模型清单快照缺少 installedAtUtcMs：$file")
        val manifestObject = root["manifest"]?.jsonObject
            ?: throw IllegalStateException("模型清单快照缺少 manifest：$file")
        return ModelSnapshot(
            installationId = installationId,
            manifest = ManifestJson.parseManifestObject(manifestObject),
            source = source,
            userConfirmed = userConfirmed,
            installedAtUtcMs = installedAt,
        )
    }

    private fun stringValue(element: JsonElement?, field: String): String =
        element.asRequiredJsonString("模型清单快照缺少 $field", "模型清单快照 $field 必须是字符串")
}
