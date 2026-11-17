package com.echofold.capture.pcm

/** 被跳过的有效采集区间；AAC 仍保留该区间全部音频，GAP 可据此回听。 */
data class AsrOverload(
    val capturedStartMs: Long,
    val capturedEndMs: Long,
    val captureStartedMonoNs: Long,
    val captureEndedMonoNs: Long,
    val generation: Long,
)

/** 只有实现显式 GAP 协议的 ASR 才允许跳读，普通消费者仍保留可见背压。 */
interface OverloadAwareAsrSink : AsrSink {
    /** 采集线程调用：只登记过载，不等待推理锁、不推理、不发布阻塞事件。 */
    fun invalidatePending(overload: AsrOverload)

    /** 单一 ASR 消费线程调用：在途结果完成后丢弃残段、发布 GAP，再接受新音频。 */
    fun resetAfterOverload(overload: AsrOverload)
}
