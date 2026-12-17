package com.echofold.asr.internal

import java.net.URI
import java.net.URISyntaxException

/** 解析 URI；失败时由调用方抛出各自契约的异常，保留原始 [URISyntaxException] 作为 cause。 */
internal inline fun parseUriOrThrow(url: String, fail: (URISyntaxException) -> Nothing): URI =
    try {
        URI(url)
    } catch (e: URISyntaxException) {
        fail(e)
    }

/** 解析 URI；格式非法返回 `null`（调用方按各自文案拒绝）。 */
internal fun parseUriOrNull(url: String): URI? =
    try {
        URI(url)
    } catch (_: URISyntaxException) {
        null
    }

internal fun URI.isHttpsScheme(): Boolean = scheme.equals("https", ignoreCase = true)

internal fun URI.hasWebHost(): Boolean = !host.isNullOrBlank()

/** 来源三元组（scheme + host + 端口），用于重定向时判断是否同源。 */
internal data class UrlOrigin(val scheme: String, val host: String, val port: Int)

internal fun parseUrlOrigin(url: String): UrlOrigin? {
    val uri = parseUriOrNull(url) ?: return null
    val scheme = uri.scheme?.lowercase() ?: return null
    val host = uri.host?.lowercase() ?: return null
    val port = if (uri.port != -1) uri.port else if (scheme == "https") 443 else 80
    return UrlOrigin(scheme, host, port)
}
