package com.echofold.asr.install

import com.echofold.asr.internal.hasWebHost
import com.echofold.asr.internal.isHttpsScheme
import com.echofold.asr.internal.parseUriOrThrow
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URI

/**
 * 基于 [HttpURLConnection] 的 Range 下载实现（Android/JVM 均可用）：
 * 只接受 HTTPS、禁用自动重定向、`Accept-Encoding: identity` 保证偏移对应原始字节。
 */
class JdkHttpRangeClient(
    private val connectTimeoutMs: Int = 15_000,
    private val readTimeoutMs: Int = 60_000,
    private val userAgent: String = "EchoFold-ASR/1.0",
) : HttpRangeClient {
    init {
        require(connectTimeoutMs > 0) { "connectTimeoutMs 必须为正数：$connectTimeoutMs" }
        require(readTimeoutMs > 0) { "readTimeoutMs 必须为正数：$readTimeoutMs" }
    }

    override fun open(request: HttpRequest): HttpExchange {
        val uri = parseHttps(request.url)
        val connection = try {
            uri.toURL().openConnection() as HttpURLConnection
        } catch (e: IOException) {
            throw IOException("无法打开连接：${request.url}", e)
        }
        connection.instanceFollowRedirects = false
        connection.connectTimeout = connectTimeoutMs
        connection.readTimeout = readTimeoutMs
        connection.requestMethod = "GET"
        connection.setRequestProperty("User-Agent", userAgent)
        connection.setRequestProperty("Accept-Encoding", "identity")
        for ((name, value) in request.headers) connection.setRequestProperty(name, value)
        request.range?.let { connection.setRequestProperty("Range", it.headerValue()) }
        try {
            connection.connect()
            val status = connection.responseCode
            val body = if (status in 200..299) connection.inputStream
            else connection.errorStream ?: ByteArrayInputStream(ByteArray(0))
            return JdkHttpExchange(
                connection = connection,
                statusCode = status,
                location = connection.getHeaderField("Location"),
                contentRange = connection.getHeaderField("Content-Range")?.let { ContentRange.parse(it) },
                contentLength = connection.getHeaderField("Content-Length")?.toLongOrNull(),
                etag = connection.getHeaderField("ETag"),
                body = body,
            )
        } catch (e: IOException) {
            connection.disconnect()
            throw e
        }
    }

    private fun parseHttps(url: String): URI {
        val uri = parseUriOrThrow(url) { e -> throw IllegalArgumentException("URL 非法：$url", e) }
        require(uri.isHttpsScheme()) { "只允许 HTTPS 请求：$url" }
        require(uri.hasWebHost()) { "URL 缺少主机：$url" }
        return uri
    }

    private class JdkHttpExchange(
        private val connection: HttpURLConnection,
        override val statusCode: Int,
        override val location: String?,
        override val contentRange: ContentRange?,
        override val contentLength: Long?,
        override val etag: String?,
        override val body: InputStream,
    ) : HttpExchange {
        private var closed = false

        override fun close() {
            if (closed) return
            closed = true
            try {
                body.close()
            } finally {
                connection.disconnect()
            }
        }
    }
}
