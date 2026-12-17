package com.echofold.core.rerecognition

import com.echofold.core.asr.engine.ModelRef

/** 重识别请求的测试夹具：固定会话、模型与合法请求默认值。 */
internal object Fixtures {
    val MODEL = ModelRef(
        modelId = "x-asr-480-int8",
        modelVersion = "1.0.0",
        installationId = "install-0001",
        sha256 = "a".repeat(64),
    )

    const val SESSION: String = "sess-1"
    const val SEGMENT: String = "seg-1"
    const val CONFIG_HASH: String = "cfg-2026-11"
    const val CAPTURE_START_MS: Long = 0L
    const val CAPTURE_END_MS: Long = 1_000L

    fun request(
        segmentId: String = SEGMENT,
        sessionId: String = SESSION,
        sourceFinalIds: List<String> = listOf("f1", "f2"),
        capturedStartMs: Long = CAPTURE_START_MS,
        capturedEndMs: Long = CAPTURE_END_MS,
        chunkIds: List<String> = listOf("chunk-1", "chunk-2"),
        model: ModelRef = MODEL,
        asrConfigHash: String = CONFIG_HASH,
        generation: Long = 5L,
    ): RerecognitionRequest =
        RerecognitionRequest(
            segmentId = segmentId,
            sessionId = sessionId,
            sourceFinalIds = sourceFinalIds,
            capturedStartMs = capturedStartMs,
            capturedEndMs = capturedEndMs,
            chunkIds = chunkIds,
            model = model,
            asrConfigHash = asrConfigHash,
            generation = generation,
        )
}
