package com.echofold.capture.encoder

/** 编码器硬件/参数抽象层的输入格式；不依赖 `android.media.MediaFormat`。 */
data class AudioEncoderFormat(
    val mimeType: String,
    val sampleRate: Int,
    val channelCount: Int,
    val bitRate: Int,
    val aacProfile: AacProfile = AacProfile.LC,
    /** 编码器输出格式里的 `csd-0`（AAC AudioSpecificConfig）；封装器建轨需要。 */
    val codecSpecificData: ByteArray? = null,
) {
    init {
        require(mimeType.isNotBlank()) { "mimeType 不能为空白字符串" }
        require(sampleRate > 0) { "sampleRate 必须为正数：$sampleRate" }
        require(channelCount > 0) { "channelCount 必须为正数：$channelCount" }
        require(bitRate > 0) { "bitRate 必须为正数：$bitRate" }
    }

    fun toCapability(codecName: String): EncoderCapability = EncoderCapability(
        codecName = codecName,
        mimeType = mimeType,
        sampleRate = sampleRate,
        bitRate = bitRate,
        channelCount = channelCount,
    )
}

/** 编码器输出缓冲标志位；数值与 `MediaCodec.BUFFER_FLAG_*` 对齐。 */
object EncodedBufferFlags {
    const val KEY_FRAME: Int = 1
    const val END_OF_STREAM: Int = 4
}

data class EncodedBuffer(
    val data: ByteArray,
    val offset: Int,
    val size: Int,
    val presentationTimeUs: Long,
    val flags: Int,
    val isCodecConfig: Boolean,
) {
    init {
        require(offset >= 0 && size >= 0 && offset + size <= data.size) {
            "非法的编码输出视图：offset=$offset size=$size data=${data.size}"
        }
        require(presentationTimeUs >= 0L) { "presentationTimeUs 不能为负数：$presentationTimeUs" }
    }

    val isEndOfStream: Boolean get() = flags and EncodedBufferFlags.END_OF_STREAM != 0
}

/** 编码器抽象；平台错误以异常上抛，由 [AacChunkEncoder] 转成结构化失败。 */
interface AudioEncoderCodec {
    val codecName: String
    fun configure(format: AudioEncoderFormat)
    fun start()
    fun queueInput(samples: ShortArray, offset: Int, length: Int, presentationTimeUs: Long)
    fun dequeueOutput(): EncodedBuffer?
    fun signalEndOfStream()
    fun actualFormat(): AudioEncoderFormat?
    fun release()
}

/** 容器封装抽象；首个样本写入时用编码器实际格式建轨并启动封装器。 */
interface AudioContainerWriter {
    fun open(path: String)
    fun writeSample(buffer: EncodedBuffer, format: AudioEncoderFormat)
    fun finalizeAndClose()
    fun abort()
}

enum class EncoderStage { OPEN, CONFIGURE, START, WRITE, DRAIN, FINALIZE, CHECKSUM }

data class EncoderFailure(
    val stage: EncoderStage,
    val message: String,
    val cause: Throwable? = null,
)

enum class EncoderState { CREATED, OPEN, SEALED, FAILED }

sealed interface EncoderOpenResult {
    data class Opened(
        val capability: EncoderCapability,
        val diagnostics: EncoderDiagnostics,
    ) : EncoderOpenResult
    data class Failed(val failure: EncoderFailure) : EncoderOpenResult
}

sealed interface EncoderWriteResult {
    data object Written : EncoderWriteResult
    data class Failed(val failure: EncoderFailure) : EncoderWriteResult
}

sealed interface EncoderSealResult {
    data class Sealed(
        val tempPath: String,
        val sizeBytes: Long,
        val sha256: String,
        val durationMs: Long,
        val capability: EncoderCapability,
        val diagnostics: EncoderDiagnostics,
    ) : EncoderSealResult

    /** 封存失败：临时文件保留在 [tempPath]，不得删除或标记为完整块。 */
    data class Failed(val failure: EncoderFailure, val tempPath: String) : EncoderSealResult
}

/** 探测编码器能力的来源；生产实现查询 `MediaCodecList`。 */
fun interface EncoderCapabilitySource {
    fun probe(mimeType: String): EncoderCaps?
}

/** 采集侧块编码器：`open → write* → closeAndSeal`，任一步失败都返回结构化结果。 */
interface CaptureChunkEncoder {
    val state: EncoderState
    fun open(target: EncoderTarget, tempPath: String): EncoderOpenResult
    fun write(samples: ShortArray, offset: Int = 0, length: Int = samples.size): EncoderWriteResult
    fun closeAndSeal(): EncoderSealResult
    /** 放弃本次编码并尽力释放资源；幂等，不删除临时文件。 */
    fun abort()
}
