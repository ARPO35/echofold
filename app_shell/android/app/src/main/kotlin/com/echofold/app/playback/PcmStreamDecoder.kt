package com.echofold.app.playback

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.nio.ByteOrder

/** 流式 AAC/M4A 解码：逐输出缓冲回调，不把整段 PCM 留在内存。 */
internal class PcmStreamDecoder {
    data class Format(val sampleRate: Int, val channels: Int)

    /** [onFrames] 返回 false 立即停止；PTS 为首帧容器时间戳（微秒）。 */
    fun decode(
        path: String,
        startMs: Long,
        endMs: Long?,
        onFormat: (Format) -> Unit = {},
        onFrames: (ShortArray, Int, Long, Format) -> Boolean,
    ) {
        require(File(path).isFile) { "音频文件不存在：$path" }
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            val trackIndex = (0 until extractor.trackCount).firstOrNull { index ->
                extractor.getTrackFormat(index).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: throw IllegalStateException("音频文件没有音轨：$path")
            extractor.selectTrack(trackIndex)
            val inputFormat = extractor.getTrackFormat(trackIndex)
            extractor.seekTo((startMs.coerceAtLeast(0) * 1000), MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: throw IllegalStateException("音轨缺少 MIME")
            val decoder = MediaCodec.createDecoderByType(mime)
            codec = decoder
            decoder.configure(inputFormat, null, null, 0)
            decoder.start()
            val info = MediaCodec.BufferInfo()
            var format = Format(
                inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE),
                inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceAtLeast(1),
            )
            onFormat(format)
            val endUs = endMs?.let { it * 1000 }
            var inputDone = false
            var idleAfterEos = 0
            while (true) {
                if (Thread.currentThread().isInterrupted) return
                if (!inputDone) {
                    val inputIndex = decoder.dequeueInputBuffer(10_000)
                    if (inputIndex >= 0) {
                        val input = decoder.getInputBuffer(inputIndex)
                            ?: throw IllegalStateException("解码器输入缓冲不可用")
                        val size = extractor.readSampleData(input, 0)
                        if (size < 0) {
                            decoder.queueInputBuffer(inputIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inputIndex, 0, size, extractor.sampleTime, extractor.sampleFlags)
                            extractor.advance()
                        }
                    }
                }
                val outputIndex = decoder.dequeueOutputBuffer(info, 10_000)
                if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val output = decoder.outputFormat
                    format = Format(
                        output.getInteger(MediaFormat.KEY_SAMPLE_RATE),
                        output.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceAtLeast(1),
                    )
                    onFormat(format)
                    continue
                }
                if (outputIndex < 0) {
                    if (inputDone && outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER) {
                        idleAfterEos += 1
                        if (idleAfterEos > 100) return
                    }
                    continue
                }
                idleAfterEos = 0
                val buffer = decoder.getOutputBuffer(outputIndex)
                if (info.size > 0 && buffer != null) {
                    val encoding = runCatching {
                        decoder.outputFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
                    }.getOrDefault(android.media.AudioFormat.ENCODING_PCM_16BIT)
                    val samples = readPcm(buffer, info.offset, info.size, format.channels, encoding)
                    val frames = samples.size / format.channels
                    if (frames > 0) {
                        val firstPtsUs = info.presentationTimeUs.coerceAtLeast(0)
                        if (endUs != null && firstPtsUs > endUs) {
                            decoder.releaseOutputBuffer(outputIndex, false)
                            return
                        }
                        if (!onFrames(samples, frames, firstPtsUs, format)) {
                            decoder.releaseOutputBuffer(outputIndex, false)
                            return
                        }
                    }
                }
                decoder.releaseOutputBuffer(outputIndex, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
            }
        } finally {
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            extractor.release()
        }
    }

    private fun readPcm(
        buffer: java.nio.ByteBuffer,
        offset: Int,
        size: Int,
        channels: Int,
        encoding: Int,
    ): ShortArray {
        buffer.position(offset)
        buffer.limit(offset + size)
        val slice = buffer.slice().order(ByteOrder.LITTLE_ENDIAN)
        return if (encoding == android.media.AudioFormat.ENCODING_PCM_FLOAT) {
            val floatCount = size / 4
            val floats = java.nio.FloatBuffer.allocate(floatCount)
            slice.asFloatBuffer().get(floats.array())
            ShortArray(floatCount) { index ->
                (floats.get(index) * 32767f).coerceIn(-32768f, 32767f).toInt().toShort()
            }
        } else {
            val shortCount = size / 2 / channels * channels
            val out = ShortArray(shortCount)
            slice.asShortBuffer().get(out)
            out
        }
    }
}

/** 一段真实相邻音频块（绝对采音毫秒）。 */
internal data class ScratchSegment(
    val path: String,
    val sessionStartMs: Long,
    val sessionEndMs: Long,
    val startMs: Long = 0L,
)

/** 解码有界 PCM 窗口；可跨首尾相接的真实相邻块。 */
internal class PcmWindowDecoder {
    data class Window(val samples: ShortArray, val sampleRate: Int, val channels: Int, val startMs: Long)

    private data class DecodedRange(
        val samples: ShortArray,
        val sampleRate: Int,
        val channels: Int,
        val startMsInChunk: Long,
        val frameCount: Int,
    )

    /** 跨真实相邻块连续拼接，遇到真实时间缺口即停；返回真实首样本绝对毫秒。 */
    fun decodeSpan(segments: List<ScratchSegment>, fromMs: Long, toMs: Long): Window {
        if (segments.isEmpty() || toMs <= fromMs) return Window(ShortArray(0), 44_100, 1, fromMs)
        val sorted = segments.sortedBy { it.sessionStartMs }
        val parts = ArrayList<ShortArray>()
        var totalFrames = 0L
        var rate = 0
        var channels = 0
        var includedStartMs: Long? = null
        var lastEndMs: Long? = null
        for (segment in sorted) {
            if (segment.sessionEndMs <= fromMs || segment.sessionStartMs >= toMs) continue
            val previousEnd = lastEndMs
            if (previousEnd != null && segment.sessionStartMs > previousEnd) break
            val trimStart = maxOf(fromMs, segment.sessionStartMs)
            val trimEnd = minOf(toMs, segment.sessionEndMs)
            if (trimEnd <= trimStart) continue
            val chunkStartMs = segment.startMs + (trimStart - segment.sessionStartMs)
            val chunkEndMs = segment.startMs + (trimEnd - segment.sessionStartMs)
            val range = decodeRange(segment.path, chunkStartMs, chunkEndMs)
            if (range.frameCount <= 0) continue
            if (rate == 0) {
                rate = range.sampleRate
                channels = range.channels
            }
            if (range.sampleRate != rate || range.channels != channels) break
            // 解码器保留 seek 前导；PTS 是文件内偏移，要扣掉片段自身的块内起点。
            val actualStart = segment.sessionStartMs + (range.startMsInChunk - segment.startMs)
            if (includedStartMs == null) includedStartMs = maxOf(actualStart, trimStart)
            val startFrame = (((trimStart - actualStart).coerceAtLeast(0)) * rate / 1000)
                .toInt().coerceIn(0, range.frameCount)
            val endFrame = (((trimEnd - actualStart).coerceAtLeast(0)) * rate / 1000)
                .toInt().coerceIn(0, range.frameCount)
            if (endFrame <= startFrame) continue
            parts.add(range.samples.copyOfRange(startFrame * channels, endFrame * channels))
            totalFrames += (endFrame - startFrame)
            lastEndMs = segment.sessionEndMs
        }
        if (parts.isEmpty()) {
            return Window(ShortArray(0), rate.coerceAtLeast(44_100), channels.coerceAtLeast(1), fromMs)
        }
        val merged = ShortArray((totalFrames * channels).toInt())
        var cursor = 0
        for (part in parts) {
            System.arraycopy(part, 0, merged, cursor, part.size)
            cursor += part.size
        }
        return Window(merged, rate, channels, includedStartMs ?: fromMs)
    }

    private fun decodeRange(path: String, startMsInChunk: Long, endMsInChunk: Long): DecodedRange {
        val output = ArrayList<ShortArray>()
        var total = 0
        var rate = 44_100
        var channels = 1
        var firstPtsUs: Long? = null
        PcmStreamDecoder().decode(
            path = path,
            startMs = startMsInChunk,
            endMs = endMsInChunk,
            onFormat = { format -> rate = format.sampleRate; channels = format.channels },
        ) { samples, frames, ptsUs, format ->
            rate = format.sampleRate
            channels = format.channels
            if (firstPtsUs == null) firstPtsUs = ptsUs
            output.add(samples)
            total += frames
            true
        }
        val merged = ShortArray(total * channels)
        var cursor = 0
        for (chunk in output) {
            System.arraycopy(chunk, 0, merged, cursor, chunk.size)
            cursor += chunk.size
        }
        return DecodedRange(
            samples = merged,
            sampleRate = rate,
            channels = channels,
            startMsInChunk = (firstPtsUs ?: (startMsInChunk * 1000)) / 1000,
            frameCount = total,
        )
    }
}

/** 整块流式解码并下采样为 RMS/峰值包络，内存只保留包络点。 */
internal class ChunkWaveformDecoder {
    data class Point(val offsetMs: Int, val endOffsetMs: Int, val rms: Double, val peak: Double)

    fun decode(path: String, intervalMs: Int = 40): List<Point> {
        val step = intervalMs.coerceIn(10, 1000)
        val points = ArrayList<Point>()
        var rate = 44_100
        var channels = 1
        var bucketStartFrame = 0L
        var bucketFrames = 0L
        var sumSquares = 0.0
        var maxAbs = 0.0
        var totalFrames = 0L
        PcmStreamDecoder().decode(
            path = path,
            startMs = 0,
            endMs = null,
            onFormat = { format -> rate = format.sampleRate; channels = format.channels },
        ) { samples, frames, _, format ->
            if (Thread.currentThread().isInterrupted) return@decode false
            rate = format.sampleRate
            channels = format.channels
            val windowFrames = (rate.toLong() * step / 1000).coerceAtLeast(1)
            val channelsHere = channels
            for (frame in 0 until frames) {
                val base = frame * channelsHere
                for (channel in 0 until channelsHere) {
                    val value = samples[base + channel].toDouble() / 32768.0
                    sumSquares += value * value
                    val magnitude = kotlin.math.abs(value)
                    if (magnitude > maxAbs) maxAbs = magnitude
                }
                bucketFrames += 1
                totalFrames += 1
                if (bucketFrames >= windowFrames) {
                    points.add(Point(
                        (bucketStartFrame * 1000 / rate).toInt(),
                        (totalFrames * 1000 / rate).toInt(),
                        rms(sumSquares, bucketFrames * channelsHere),
                        maxAbs.coerceIn(0.0, 1.0),
                    ))
                    bucketStartFrame = totalFrames
                    bucketFrames = 0
                    sumSquares = 0.0
                    maxAbs = 0.0
                }
            }
            true
        }
        if (bucketFrames > 0) {
            points.add(Point(
                (bucketStartFrame * 1000 / rate).toInt(),
                (totalFrames * 1000 / rate).toInt(),
                rms(sumSquares, bucketFrames * channels),
                maxAbs.coerceIn(0.0, 1.0),
            ))
        }
        return points
    }

    private fun rms(sumSquares: Double, sampleCount: Long): Double {
        if (sampleCount <= 0) return 0.0
        return kotlin.math.sqrt(sumSquares / sampleCount).coerceIn(0.0, 1.0)
    }
}
