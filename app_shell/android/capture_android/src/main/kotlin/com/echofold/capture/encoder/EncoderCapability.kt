package com.echofold.capture.encoder

import kotlin.math.abs

/** AAC 编码档次；本阶段只使用 AAC-LC。 */
enum class AacProfile { LC }

/** 编码目标参数；实际能否达到由设备编码器决定，不虚标。 */
data class EncoderTarget(
    val sampleRate: Int,
    val channelCount: Int = 1,
    val bitRate: Int = DEFAULT_BIT_RATE,
    val mimeType: String = MIME_AAC,
    val aacProfile: AacProfile = AacProfile.LC,
) {
    init {
        require(sampleRate > 0) { "sampleRate 必须为正数：$sampleRate" }
        require(channelCount in 1..2) { "本阶段只支持 1 或 2 声道：$channelCount" }
        require(bitRate > 0) { "bitRate 必须为正数：$bitRate" }
        require(mimeType.isNotBlank()) { "mimeType 不能为空白字符串" }
    }
}

/** 编码器实际上报参数；取不到输出格式时才回落到请求值。 */
data class EncoderCapability(
    val codecName: String,
    val mimeType: String,
    val sampleRate: Int,
    val bitRate: Int,
    val channelCount: Int,
) {
    init {
        require(mimeType.isNotBlank()) { "mimeType 不能为空白字符串" }
        require(sampleRate > 0) { "sampleRate 必须为正数：$sampleRate" }
        require(bitRate > 0) { "bitRate 必须为正数：$bitRate" }
        require(channelCount > 0) { "channelCount 必须为正数：$channelCount" }
    }
}

/** 探测到的编码器能力范围，用于配置前夹取目标参数。 */
data class EncoderCaps(
    val codecName: String,
    val mimeType: String,
    val supportedSampleRates: Set<Int>,
    val bitRateRange: IntRange,
    val maxChannelCount: Int,
    val supportsAacLc: Boolean = true,
) {
    init {
        require(codecName.isNotBlank()) { "codecName 不能为空白字符串" }
        require(mimeType.isNotBlank()) { "mimeType 不能为空白字符串" }
        require(maxChannelCount > 0) { "maxChannelCount 必须为正数：$maxChannelCount" }
        require(bitRateRange.first > 0 && bitRateRange.first <= bitRateRange.last) {
            "bitRateRange 非法：$bitRateRange"
        }
    }
}

enum class DeviationField { SAMPLE_RATE, BIT_RATE, CHANNEL_COUNT, CODEC_PROFILE }

data class EncoderDeviation(val dimension: DeviationField, val target: Int, val actual: Int) {
    val message: String
        get() = when (dimension) {
            DeviationField.SAMPLE_RATE -> "采样率目标 $target Hz，实际 $actual Hz"
            DeviationField.BIT_RATE -> "码率目标 $target bit/s，实际 $actual bit/s"
            DeviationField.CHANNEL_COUNT -> "声道目标 $target，实际 $actual"
            DeviationField.CODEC_PROFILE -> "编码档次目标 $target，实际 $actual"
        }
}

data class EncoderDiagnostics(
    val target: EncoderTarget,
    val actual: EncoderCapability,
    val deviations: List<EncoderDeviation>,
) {
    val matchesTarget: Boolean get() = deviations.isEmpty()
    val summary: String
        get() = if (deviations.isEmpty()) "编码参数与目标一致"
        else deviations.joinToString("；") { it.message }
}

data class EncoderResolution(val target: EncoderTarget, val deviations: List<EncoderDeviation>)

/** 配置前夹取与打开后按实际参数诊断的纯函数。 */
object EncoderCapabilityDiagnostics {
    fun resolve(target: EncoderTarget, caps: EncoderCaps): EncoderResolution? {
        if (caps.supportedSampleRates.isEmpty()) return null
        val sampleRate = if (target.sampleRate in caps.supportedSampleRates) {
            target.sampleRate
        } else {
            caps.supportedSampleRates.minWith(
                compareBy<Int> { abs(it - target.sampleRate) }.thenBy { it },
            )
        }
        val bitRate = target.bitRate.coerceIn(caps.bitRateRange.first, caps.bitRateRange.last)
        val channelCount = target.channelCount.coerceIn(1, caps.maxChannelCount)
        val deviations = buildList {
            if (sampleRate != target.sampleRate) add(EncoderDeviation(DeviationField.SAMPLE_RATE, target.sampleRate, sampleRate))
            if (bitRate != target.bitRate) add(EncoderDeviation(DeviationField.BIT_RATE, target.bitRate, bitRate))
            if (channelCount != target.channelCount) add(EncoderDeviation(DeviationField.CHANNEL_COUNT, target.channelCount, channelCount))
            // 不支持 AAC-LC 时不能换成 HE（会改变证据音频特征），只记录偏差。
            if (!caps.supportsAacLc && target.aacProfile == AacProfile.LC) {
                add(EncoderDeviation(DeviationField.CODEC_PROFILE, 2, 0))
            }
        }
        return EncoderResolution(
            target = target.copy(sampleRate = sampleRate, bitRate = bitRate, channelCount = channelCount),
            deviations = deviations,
        )
    }

    fun evaluate(target: EncoderTarget, actual: EncoderCapability): EncoderDiagnostics {
        val deviations = buildList {
            if (actual.sampleRate != target.sampleRate) add(EncoderDeviation(DeviationField.SAMPLE_RATE, target.sampleRate, actual.sampleRate))
            if (actual.bitRate != target.bitRate) add(EncoderDeviation(DeviationField.BIT_RATE, target.bitRate, actual.bitRate))
            if (actual.channelCount != target.channelCount) add(EncoderDeviation(DeviationField.CHANNEL_COUNT, target.channelCount, actual.channelCount))
        }
        return EncoderDiagnostics(target = target, actual = actual, deviations = deviations)
    }
}

/** 契约规定的目标码率（bit/s）。 */
const val DEFAULT_BIT_RATE: Int = 192_000

/** AAC-LC 的 MIME 类型；与 `MediaFormat.MIMETYPE_AUDIO_AAC` 一致。 */
const val MIME_AAC: String = "audio/mp4a-latm"
