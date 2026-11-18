package com.echofold.app.recordings

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Media3 Transformer 实现：同一容器序列转封装或按需 AAC 重编码。
 *
 * 输入是有序 `SEALED` 块，序列内不加 gap，因此产物不含暂停静音；格式一致时
 * `setTransmuxAudio(true)` 直接复用 AAC 采样，只有 `allowReencode` 才转码。
 * Transformer 必须在带 Looper 的线程上创建与访问，这里用独立 HandlerThread 串行执行。
 */
internal class Media3AudioExporter(private val context: Context) : AudioExportEngine, AutoCloseable {
    private val thread = HandlerThread("echofold-media3-export").apply { start() }
    private val handler = Handler(thread.looper)

    override fun export(plan: AudioExportPlan, target: File, checkCancelled: () -> Boolean): ExportProduct {
        require(plan.inputs.isNotEmpty()) { "导出计划没有输入" }
        target.absoluteFile.parentFile?.let { parent ->
            check(parent.isDirectory || parent.mkdirs()) { "无法创建导出目录：$parent" }
        }
        val done = CountDownLatch(1)
        val product = AtomicReference<ExportProduct?>()
        val failure = AtomicReference<Throwable?>()
        val cancelled = AtomicBoolean(false)
        val transformerRef = AtomicReference<Transformer?>()
        handler.post {
            try {
                val items =
                    plan.inputs.map { input ->
                        EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(input.file)))
                            .setRemoveAudio(false)
                            .setRemoveVideo(true)
                            .build()
                    }
                val composition =
                    Composition.Builder(listOf(EditedMediaItemSequence.withAudioFrom(items)))
                        .setTransmuxAudio(!plan.reencode)
                        .build()
                val transformer =
                    Transformer.Builder(context.applicationContext)
                        .setAudioMimeType(MimeTypes.AUDIO_AAC)
                        .addListener(
                            object : Transformer.Listener {
                                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                                    product.set(
                                        ExportProduct(
                                            path = target.absolutePath,
                                            durationMs = exportResult.approximateDurationMs,
                                            codec = "aac",
                                            bitRate = exportResult.averageAudioBitrate,
                                            sampleRate = exportResult.sampleRate,
                                        ),
                                    )
                                    done.countDown()
                                }

                                override fun onError(
                                    composition: Composition,
                                    exportResult: ExportResult,
                                    exportException: androidx.media3.transformer.ExportException,
                                ) {
                                    failure.set(exportException)
                                    done.countDown()
                                }
                            },
                        )
                        .build()
                transformerRef.set(transformer)
                transformer.start(composition, target.absolutePath)
            } catch (error: Throwable) {
                failure.set(error)
                done.countDown()
            }
        }
        while (!done.await(CANCEL_POLL_MS, TimeUnit.MILLISECONDS)) {
            if (checkCancelled()) {
                cancelled.set(true)
                handler.post { transformerRef.get()?.cancel() }
                done.await(CANCEL_GRACE_SECONDS, TimeUnit.SECONDS)
                break
            }
        }
        if (cancelled.get()) throw ExportCancelledException()
        failure.get()?.let { throw it }
        return product.get() ?: throw IllegalStateException("导出未返回产物参数")
    }

    override fun close() {
        handler.post { }
        thread.quitSafely()
    }

    private companion object {
        const val CANCEL_POLL_MS = 50L
        const val CANCEL_GRACE_SECONDS = 30L
    }
}

/**
 * 产物校验：长度与时长符合有效音频，且容器首尾都能实际解码出音频。
 *
 * 只解码开头与尾部附近少量采样，避免长会话导出后再次整段解码的耗时；不解码完整文件本身
 * 不足以证明尾部，因此必须真送到 MediaCodec 拿到输出缓冲。
 */
internal class AndroidExportProductVerifier : ExportProductVerifier {
    override fun verify(file: File, expectedDurationMs: Long): Long {
        if (!file.isFile || file.length() == 0L) {
            throw RecordingChannelException("EXPORT_FAILED", "导出产物为空")
        }
        val retriever = MediaMetadataRetriever()
        val durationMs =
            try {
                retriever.setDataSource(file.absolutePath)
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                    ?: throw RecordingChannelException("EXPORT_FAILED", "无法读取导出产物时长")
            } catch (error: RecordingChannelException) {
                throw error
            } catch (error: Exception) {
                throw RecordingChannelException("EXPORT_FAILED", "导出产物不可解析：${error.message}", error)
            } finally {
                runCatching { retriever.release() }
            }
        val toleranceMs = maxOf(DURATION_TOLERANCE_MS, expectedDurationMs / 100)
        if (kotlin.math.abs(durationMs - expectedDurationMs) > toleranceMs) {
            throw RecordingChannelException(
                "EXPORT_FAILED",
                "导出产物时长 ${durationMs}ms 与有效音频 ${expectedDurationMs}ms 不符",
            )
        }
        verifyDecodable(file, durationMs)
        return durationMs
    }

    private fun verifyDecodable(file: File, durationMs: Long) {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.absolutePath)
            val trackIndex = (0 until extractor.trackCount).firstOrNull { index ->
                extractor.getTrackFormat(index).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: throw RecordingChannelException("EXPORT_FAILED", "导出产物没有音频轨道")
            extractor.selectTrack(trackIndex)
            val format = extractor.getTrackFormat(trackIndex)
            requireDecodes(extractor, format, "开头")
            val tailUs = maxOf(0L, durationMs * 1000L - TAIL_WINDOW_MS * 1000L)
            extractor.seekTo(tailUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            requireDecodes(extractor, format, "尾部")
        } catch (error: RecordingChannelException) {
            throw error
        } catch (error: Exception) {
            throw RecordingChannelException("EXPORT_FAILED", "导出产物不可解码：${error.message}", error)
        } finally {
            runCatching { extractor.release() }
        }
    }

    private fun requireDecodes(extractor: MediaExtractor, format: MediaFormat, position: String) {
        val mime = format.getString(MediaFormat.KEY_MIME)
            ?: throw RecordingChannelException("EXPORT_FAILED", "导出产物音频轨道缺少 MIME")
        val codec =
            try {
                MediaCodec.createDecoderByType(mime)
            } catch (error: Exception) {
                throw RecordingChannelException("EXPORT_FAILED", "导出产物解码器不可用：${error.message}", error)
            }
        try {
            codec.configure(format, null, null, 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            var outputBuffers = 0
            var inputDone = false
            var loops = 0
            while (outputBuffers < REQUIRED_OUTPUT_BUFFERS && loops < MAX_DECODE_LOOPS) {
                loops++
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(DEQUEUE_TIMEOUT_US)
                    if (inputIndex >= 0) {
                        val buffer = codec.getInputBuffer(inputIndex)
                            ?: throw RecordingChannelException("EXPORT_FAILED", "导出产物解码输入缓冲区不可用")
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
                val outputIndex = codec.dequeueOutputBuffer(info, DEQUEUE_TIMEOUT_US)
                if (outputIndex >= 0) {
                    codec.releaseOutputBuffer(outputIndex, false)
                    if (info.size > 0) outputBuffers++
                }
            }
            if (outputBuffers == 0) {
                throw RecordingChannelException("EXPORT_FAILED", "导出产物${position}无法解码出音频")
            }
        } catch (error: RecordingChannelException) {
            throw error
        } catch (error: Exception) {
            throw RecordingChannelException("EXPORT_FAILED", "导出产物${position}解码失败：${error.message}", error)
        } finally {
            runCatching { codec.stop() }
            runCatching { codec.release() }
        }
    }

    private companion object {
        const val DURATION_TOLERANCE_MS = 250L
        const val TAIL_WINDOW_MS = 2_000L
        const val REQUIRED_OUTPUT_BUFFERS = 2
        const val MAX_DECODE_LOOPS = 400
        const val DEQUEUE_TIMEOUT_US = 10_000L
    }
}