package com.echofold.capture.pcm

import com.echofold.core.asr.engine.PcmFrame
import com.echofold.core.model.DispatchState

/** 一路 PCM 车道消费者；同一帧缓冲区会共享给多条车道，实现不得修改 samples。 */
interface PcmLaneConsumer {
    fun accept(frame: PcmFrame)
}

interface AsrSink : PcmLaneConsumer

interface EncoderSink : PcmLaneConsumer

/** 编码车道生命周期；暂停/停止必须在所有已接受 PCM 排空后封存。 */
interface LifecycleEncoderSink : EncoderSink {
    val capturedMs: Long
    val framesUntilBoundary: Long get() = Long.MAX_VALUE
    fun prepareNextChunk() {}
    fun start(sampleRate: Int)
    fun pause()
    fun resume()
    fun stop()
}

interface AmplitudeSink : PcmLaneConsumer

data class LaneMetrics(
    val laneId: String,
    val capacityFrames: Int,
    val depth: Int,
    val highWatermark: Int,
    val acceptedCount: Long,
    val rejectedCount: Long,
    val consumerFailureCount: Long,
    val oldestEnqueuedMonoNs: Long?,
    val newestEnqueuedMonoNs: Long?,
    val blocked: Boolean,
)

data class LaneSubscription(
    val laneId: String,
    val capacityFrames: Int,
    val sink: PcmLaneConsumer,
) {
    init {
        require(laneId.isNotBlank()) { "laneId 不能为空白字符串" }
        require(capacityFrames > 0) { "车道容量必须为正数：$capacityFrames" }
    }
}

sealed interface DispatchResult {
    data class Accepted(val frameIndex: Long) : DispatchResult
    /** 至少一路满：本帧未被任何车道接受（先校验后提交），分发进入 BLOCKED。 */
    data class Backpressured(val laneId: String, val metrics: LaneMetrics) : DispatchResult
    data object Blocked : DispatchResult
}

/**
 * 单路 PCM 有界分发器：一次提交复制一份 PCM 后同时入队各车道；
 * 任一路容量不足则整体拒绝，避免半分发；消费者异常放回队首并进入 BLOCKED。
 */
class PcmDispatcher(
    private val sessionId: String,
    val sampleRate: Int,
    subscriptions: List<LaneSubscription>,
) {
    init {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        require(sampleRate > 0) { "sampleRate 必须为正数：$sampleRate" }
        require(subscriptions.isNotEmpty()) { "至少需要一条分发车道" }
        require(subscriptions.map { it.laneId }.toSet().size == subscriptions.size) {
            "车道 ID 必须唯一：${subscriptions.map { it.laneId }}"
        }
    }

    private val lock = Any()
    private val lanes: List<Lane> = subscriptions.map { Lane(it) }
    private val lanesById: Map<String, Lane> = lanes.associateBy { it.id }

    @Volatile
    private var dispatchState: DispatchState = DispatchState.RUNNING

    @Volatile
    var blockingLaneId: String? = null
        private set

    private var lastAcceptedFrameIndex: Long = -1L

    val state: DispatchState get() = dispatchState

    fun hasCapacity(): Boolean = synchronized(lock) {
        dispatchState != DispatchState.BLOCKED && lanes.all { it.depth < it.capacity }
    }

    @Volatile
    var lastConsumerFailure: Throwable? = null
        private set

    fun submit(
        frameIndex: Long,
        monoNs: Long,
        capturedStartMs: Long,
        samples: ShortArray,
        offset: Int = 0,
        length: Int = samples.size,
    ): DispatchResult {
        require(frameIndex >= 0L) { "frameIndex 不能为负数：$frameIndex" }
        require(monoNs >= 0L) { "monoNs 不能为负数：$monoNs" }
        require(capturedStartMs >= 0L) { "capturedStartMs 不能为负数：$capturedStartMs" }
        require(offset >= 0 && length > 0 && offset + length <= samples.size) {
            "非法的 PCM 视图：offset=$offset length=$length samples=${samples.size}"
        }

        synchronized(lock) {
            if (dispatchState == DispatchState.BLOCKED) return DispatchResult.Blocked
            require(frameIndex > lastAcceptedFrameIndex) {
                "frameIndex 必须严格递增：$frameIndex 不大于 $lastAcceptedFrameIndex"
            }
            val saturated = lanes.firstOrNull { it.depth >= it.capacity }
            if (saturated != null) {
                saturated.rejectedCount++
                enterBlockedLocked(saturated.id)
                return DispatchResult.Backpressured(saturated.id, saturated.metricsLocked(blocked = true))
            }

            val frame = PcmFrame(
                sessionId = sessionId,
                frameIndex = frameIndex,
                monoNs = monoNs,
                capturedStartMs = capturedStartMs,
                sampleRate = sampleRate,
                samples = samples.copyOfRange(offset, offset + length),
            )
            for (lane in lanes) {
                lane.frames.addLast(frame)
                lane.depth++
                lane.acceptedCount++
                if (lane.depth > lane.highWatermark) lane.highWatermark = lane.depth
                lane.newestEnqueuedMonoNs = monoNs
                if (lane.oldestEnqueuedMonoNs == null) lane.oldestEnqueuedMonoNs = monoNs
            }
            lastAcceptedFrameIndex = frameIndex
            return DispatchResult.Accepted(frameIndex)
        }
    }

    fun drain(laneId: String, maxFrames: Int = Int.MAX_VALUE): Int {
        require(maxFrames > 0) { "maxFrames 必须为正数：$maxFrames" }
        val lane = lanesById[laneId] ?: throw IllegalArgumentException("未知车道：$laneId")

        var consumed = 0
        while (consumed < maxFrames) {
            val frame = synchronized(lock) { lane.frames.removeFirstOrNull() } ?: return consumed
            try {
                lane.sink.accept(frame)
                consumed++
            } catch (error: Throwable) {
                lastConsumerFailure = error
                // 失败帧放回队首，不得伪装成成功消费。
                synchronized(lock) {
                    lane.frames.addFirst(frame)
                    lane.consumerFailureCount++
                    enterBlockedLocked(lane.id)
                }
                return consumed
            }
            synchronized(lock) {
                lane.depth--
                lane.oldestEnqueuedMonoNs = lane.frames.firstOrNull()?.monoNs
            }
        }
        return consumed
    }

    fun metricsOf(laneId: String): LaneMetrics? = synchronized(lock) {
        val blocked = dispatchState == DispatchState.BLOCKED
        lanesById[laneId]?.metricsLocked(blocked)
    }

    /** 块占位/编码器初始化完成后放行；只清除 BLOCKED 标记并保留历史计数。 */
    fun releaseBlock(): Boolean = synchronized(lock) {
        val wasBlocked = dispatchState == DispatchState.BLOCKED
        dispatchState = DispatchState.RUNNING
        blockingLaneId = null
        wasBlocked
    }

    fun totalDepth(): Int = synchronized(lock) { lanes.sumOf { it.depth } }

    private fun enterBlockedLocked(laneId: String) {
        dispatchState = DispatchState.BLOCKED
        blockingLaneId = laneId
    }

    private class Lane(subscription: LaneSubscription) {
        val id: String = subscription.laneId
        val capacity: Int = subscription.capacityFrames
        val sink: PcmLaneConsumer = subscription.sink
        val frames: ArrayDeque<PcmFrame> = ArrayDeque(capacity)
        var depth: Int = 0
        var highWatermark: Int = 0
        var acceptedCount: Long = 0
        var rejectedCount: Long = 0
        var consumerFailureCount: Long = 0
        var oldestEnqueuedMonoNs: Long? = null
        var newestEnqueuedMonoNs: Long? = null

        fun metricsLocked(blocked: Boolean): LaneMetrics = LaneMetrics(
            laneId = id,
            capacityFrames = capacity,
            depth = depth,
            highWatermark = highWatermark,
            acceptedCount = acceptedCount,
            rejectedCount = rejectedCount,
            consumerFailureCount = consumerFailureCount,
            oldestEnqueuedMonoNs = oldestEnqueuedMonoNs,
            newestEnqueuedMonoNs = newestEnqueuedMonoNs,
            blocked = blocked,
        )
    }
}
