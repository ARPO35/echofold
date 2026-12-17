package com.echofold.app

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.nio.ByteOrder
import kotlin.math.roundToLong

/** 回调缓冲区只在本次调用内有效；sampleOffset 是块内解码时间，不是 UTC。 */
internal fun interface RerecognitionAudioDecoder {
    fun decode(file: File, checkCancelled: () -> Unit, onPcm: (ShortArray, Int, Long, Int) -> Unit)
}

/** 从本地封存的 AAC/M4A 顺序解码；不 seek，避免丢失裁切点前的解码依赖。 */
internal class AacRerecognitionDecoder : RerecognitionAudioDecoder {
    override fun decode(file: File, checkCancelled: () -> Unit, onPcm: (ShortArray, Int, Long, Int) -> Unit) {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var started = false
        try {
            extractor.setDataSource(file.absolutePath)
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) == "audio/mp4a-latm"
            } ?: error("音频块不包含 AAC 轨道")
            extractor.selectTrack(track)
            val inputFormat = extractor.getTrackFormat(track)
            inputFormat.setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            val active = MediaCodec.createDecoderByType("audio/mp4a-latm")
            codec = active
            active.configure(inputFormat, null, null, 0)
            active.start()
            started = true
            var rate = inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var pcmEncoding = AudioFormat.ENCODING_PCM_16BIT
            var inputEnded = false
            var outputEnded = false
            var pcm = ShortArray(0)
            val info = MediaCodec.BufferInfo()
            var lastProgress = System.nanoTime()
            while (!outputEnded) {
                checkCancelled()
                var progressed = false
                if (!inputEnded) {
                    val index = active.dequeueInputBuffer(10_000)
                    if (index >= 0) {
                        val input = checkNotNull(active.getInputBuffer(index))
                        input.clear()
                        val size = extractor.readSampleData(input, 0)
                        if (size < 0) {
                            active.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputEnded = true
                        } else {
                            active.queueInputBuffer(index, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                        progressed = true
                    }
                }
                when (val index = active.dequeueOutputBuffer(info, 10_000)) {
                    MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val format = active.outputFormat
                        rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        pcmEncoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                            format.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        } else {
                            AudioFormat.ENCODING_PCM_16BIT
                        }
                        progressed = true
                    }

                    else -> if (index >= 0) {
                        try {
                            require(rate > 0 && channels in 1..8) { "解码 PCM 格式非法" }
                            require(pcmEncoding == AudioFormat.ENCODING_PCM_16BIT) { "解码器未提供 PCM16" }
                            if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                                require(info.size % (2 * channels) == 0) { "解码 PCM 帧不完整" }
                                val count = info.size / (2 * channels)
                                if (pcm.size < count) pcm = ShortArray(count)
                                val output = checkNotNull(active.getOutputBuffer(index)).order(ByteOrder.nativeOrder())
                                output.position(info.offset)
                                output.limit(info.offset + info.size)
                                for (frame in 0 until count) {
                                    var sum = 0
                                    repeat(channels) { sum += output.short.toInt() }
                                    pcm[frame] = (sum / channels).toShort()
                                }
                                // 微秒容器时间戳有取整误差，四舍五入回原始采样点。
                                val offset = (info.presentationTimeUs.toDouble() * rate / 1_000_000).roundToLong()
                                onPcm(pcm, count, offset, rate)
                            }
                            outputEnded = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                        } finally {
                            active.releaseOutputBuffer(index, false)
                        }
                        progressed = true
                    }
                }
                if (progressed) lastProgress = System.nanoTime()
                check(System.nanoTime() - lastProgress < 10_000_000_000L) { "AAC 解码器无响应" }
            }
        } finally {
            try {
                codec?.let { active ->
                    try {
                        if (started) active.stop()
                    } finally {
                        active.release()
                    }
                }
            } finally {
                extractor.release()
            }
        }
    }
}

/**
 * 在固定的 16k 采样网格上插值，不按解码缓冲重启相位；相邻毫秒边界落在同一 16k 网格。
 */
internal class RerecognitionClipResampler(
    private val startInChunkMs: Long,
    private val durationMs: Long,
    private val expectedRate: Int,
    private val emit: (Short) -> Unit,
) {
    private val outputCount = Math.multiplyExact(durationMs, 16L)
    private val firstTarget = Math.multiplyExact(startInChunkMs, 16L)
    private var emitted = 0L
    private var previousIndex: Long? = null
    private var previousSample: Short = 0

    init {
        require(startInChunkMs >= 0 && durationMs > 0 && expectedRate > 0)
        Math.multiplyExact(Math.addExact(firstTarget, outputCount), expectedRate.toLong())
    }

    fun accept(samples: ShortArray, count: Int, sampleOffset: Long, sampleRate: Int) {
        require(sampleRate == expectedRate) { "音频块采样率与封存元数据不符" }
        require(count in 0..samples.size)
        for (i in 0 until count) {
            if (emitted == outputCount) return
            val index = sampleOffset + i
            val previous = previousIndex
            // 某些解码器重复返回边界样本；不重复送入识别。
            if (previous != null && index <= previous) continue
            val numerator = (firstTarget + emitted) * expectedRate
            val left = numerator / 16_000
            if (index > left && previous != left) error("音频块解码缺失裁切区间内的采样点")
            while (emitted < outputCount) {
                val target = (firstTarget + emitted) * expectedRate
                val targetLeft = target / 16_000
                val remainder = target % 16_000
                if (targetLeft == index && remainder == 0L) {
                    emit(samples[i])
                } else if (previous == targetLeft && index == targetLeft + 1) {
                    val value = previousSample.toLong() * (16_000 - remainder) + samples[i].toLong() * remainder
                    emit((value / 16_000).toShort())
                } else break
                emitted++
            }
            previousIndex = index
            previousSample = samples[i]
        }
    }

    fun finish() {
        // 最后一个分数采样点只允许延拓已存在的最后一个样本，不能填补截断音频。
        if (emitted + 1 == outputCount) {
            val target = (firstTarget + emitted) * expectedRate
            if (target / 16_000 == previousIndex && target % 16_000 != 0L) {
                emit(previousSample)
                emitted++
            }
        }
        check(emitted == outputCount) { "音频块未完整覆盖请求区间" }
    }
}
