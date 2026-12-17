package com.echofold.asr.install

import com.echofold.asr.internal.parseUriOrNull
import java.io.IOException
import java.io.InputStream

/** HTTP Range 请求的闭区间；`endInclusive == null` 表示从 start 到文件末尾。 */
data class ByteRange(
    val startInclusive: Long,
    val endInclusive: Long? = null,
) {
    init {
        require(startInclusive >= 0L) { "Range 起点不能为负数：$startInclusive" }
        endInclusive?.let { require(it >= startInclusive) { "Range 终点($it)不能早于起点($startInclusive)" } }
    }

    fun headerValue(): String = "bytes=$startInclusive-${endInclusive ?: ""}"
}

/** 解析后的 `Content-Range`；总长度为 `*` 时为 `null`。 */
data class ContentRange(
    val startInclusive: Long,
    val endInclusive: Long,
    val totalLength: Long?,
) {
    companion object {
        private val PATTERN = Regex("^bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)$", RegexOption.IGNORE_CASE)

        /** 解析失败返回 `null`（调用方必须把缺失/非法 Content-Range 视为不可续传）。 */
        fun parse(header: String): ContentRange? {
            val match = PATTERN.find(header.trim()) ?: return null
            val start = match.groupValues[1].toLongOrNull() ?: return null
            val end = match.groupValues[2].toLongOrNull() ?: return null
            if (end < start) return null
            val totalText = match.groupValues[3]
            val total = if (totalText == "*") null else totalText.toLongOrNull() ?: return null
            return ContentRange(start, end, total)
        }
    }
}

/** 一次下载请求；只允许 HTTPS，重定向的逐跳校验由安装器负责。 */
data class HttpRequest(
    val url: String,
    val headers: Map<String, String> = emptyMap(),
    val range: ByteRange? = null,
) {
    init {
        val scheme = parseUriOrNull(url)?.scheme?.lowercase() ?: throw IllegalArgumentException("URL 非法：$url")
        require(scheme == "https") { "只允许 HTTPS 请求：$url" }
        require(headers.keys.none { it.equals("Range", ignoreCase = true) }) {
            "Range 头必须通过 range 参数传入，不得混入 headers"
        }
    }
}

/** 已打开的 HTTP 响应；客户端不得自行跟随重定向，3xx 原样返回 [location]。 */
interface HttpExchange : AutoCloseable {
    val statusCode: Int
    val location: String?
    val contentRange: ContentRange?
    val contentLength: Long?
    val etag: String?
    val body: InputStream

    override fun close()
}

/** 可注入的 HTTP 客户端抽象；生产实现见 [JdkHttpRangeClient]。 */
interface HttpRangeClient {
    @Throws(IOException::class)
    fun open(request: HttpRequest): HttpExchange
}
