package com.echofold.app.recordings

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import com.echofold.core.chunk.ChunkContainerProbe
import com.echofold.core.chunk.ProbeReport
import java.io.File
import java.security.MessageDigest

/**
 * 用 Android MediaExtractor + MediaCodec 实际解码探测块文件。
 *
 * 恢复流程只有在解码到 EOS 后才允许把块补交 `SEALED`；解码中途失败但已有输出时报告
 * 可解码前缀（交给 `RecoveryScanner` 量化），头部不可解析时报告不可读。
 */
internal class AndroidChunkProbe : ChunkContainerProbe {
    override fun probe(path: String): ProbeReport {
        val file = File(path)
        if (!file.isFile) return ProbeReport.Unreadable("文件不存在")
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            val trackIndex = audioTrack(extractor) ?: return ProbeReport.Unreadable("没有音频轨道")
            extractor.selectTrack(trackIndex)
            val format = extractor.getTrackFormat(trackIndex)
            val checksum = sha256(file)
            val declaredDurationMs =
                if (format.containsKey(MediaFormat.KEY_DURATION)) format.getLong(MediaFormat.KEY_DURATION) / 1000 else 0L
            return when (val decoded = decodeToEnd(extractor, format)) {
                is DecodeOutcome.Full ->
                    ProbeReport.Complete(maxOf(decoded.decodedMs, declaredDurationMs), file.length(), checksum)

                is DecodeOutcome.Prefix -> ProbeReport.Partial(decoded.decodedMs, file.length())
                is DecodeOutcome.Broken -> ProbeReport.Unreadable(decoded.reason)
            }
        } catch (error: Exception) {
            return ProbeReport.Unreadable(error.message ?: "容器探测失败")
        } finally {
            runCatching { extractor.release() }
        }
    }

    private fun audioTrack(extractor: MediaExtractor): Int? {
        for (index in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(index).getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith("audio/")) return index
        }
        return null
    }

    private sealed interface DecodeOutcome {
        data class Full(val decodedMs: Long) : DecodeOutcome

        data class Prefix(val decodedMs: Long) : DecodeOutcome

        data class Broken(val reason: String) : DecodeOutcome
    }

    private fun decodeToEnd(extractor: MediaExtractor, format: MediaFormat): DecodeOutcome {
        val mime = format.getString(MediaFormat.KEY_MIME)
            ?: return DecodeOutcome.Broken("音频轨道缺少 MIME")
        val codec =
            try {
                MediaCodec.createDecoderByType(mime)
            } catch (error: Exception) {
                return DecodeOutcome.Broken("解码器不可用：${error.message}")
            }
        var decodedUs = 0L
        var producedOutput = false
        try {
            codec.configure(format, null, null, 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            while (!outputDone) {
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(DEQUEUE_TIMEOUT_US)
                    if (inputIndex >= 0) {
                        val buffer = codec.getInputBuffer(inputIndex)
                            ?: return DecodeOutcome.Broken("解码输入缓冲区不可用")
                        val size = extractor.readSampleData(buffer, 0)
                        if (size < 0) {
                            codec.queueInputBuffer(inputIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(inputIndex, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                when (val outputIndex = codec.dequeueOutputBuffer(info, DEQUEUE_TIMEOUT_US)) {
                    MediaCodec.INFO_TRY_AGAIN_LATER, MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> Unit

                    else -> {
                        if (outputIndex >= 0) {
                            codec.releaseOutputBuffer(outputIndex, false)
                            if (info.size > 0) {
                                producedOutput = true
                                decodedUs = maxOf(decodedUs, info.presentationTimeUs)
                            }
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                        }
                    }
                }
            }
            return DecodeOutcome.Full(decodedUs / 1000)
        } catch (error: Exception) {
            return if (producedOutput) {
                DecodeOutcome.Prefix(decodedUs / 1000)
            } else {
                DecodeOutcome.Broken(error.message ?: "解码失败")
            }
        } finally {
            runCatching { codec.stop() }
            runCatching { codec.release() }
        }
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().buffered().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private companion object {
        const val DEQUEUE_TIMEOUT_US = 10_000L
    }
}