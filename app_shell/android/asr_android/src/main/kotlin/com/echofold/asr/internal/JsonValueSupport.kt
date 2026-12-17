package com.echofold.asr.internal

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive

/** 读取必填 JSON 字符串字段；缺失与非字符串使用调用方给定的错误文案。 */
internal fun JsonElement?.asRequiredJsonString(missingMessage: String, typeMessage: String): String {
    val primitive = this as? JsonPrimitive
        ?: throw IllegalStateException(if (this == null) missingMessage else typeMessage)
    if (!primitive.isString) throw IllegalStateException(typeMessage)
    return primitive.content
}
