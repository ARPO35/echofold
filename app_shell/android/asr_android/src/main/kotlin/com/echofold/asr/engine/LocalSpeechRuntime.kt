package com.echofold.asr.engine

import com.echofold.asr.repository.ModelSnapshotJson
import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.AsrEngineException
import com.echofold.core.asr.engine.PcmFrame
import java.io.Closeable
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/** 时间为实际输入 PCM 区间，不代表 SenseVoice 提供逐词时间戳。 */
data class LocalSpeechSegment(
    val text: String,
    val capturedStartMs: Long,
    val capturedEndMs: Long,
    val captureStartedMonoNs: Long,
    val captureEndedMonoNs: Long,
)

data class LocalSpeakerSpan(
    val capturedStartMs: Long,
    val capturedEndMs: Long,
    val speakerId: String?,
    val status: String,
    val revision: Long,
    val confidence: Double?,
)

/**
 * SenseVoice 权重复用、每会话独立 VAD/聚类。调用方持整包租约直到本 runtime.close。
 * 采样率固定 16k；上游负责有状态重采样。所有 session 的 ASR decode 由 backend 串行化。
 * close 会冲刷短尾并等待有界 speaker 工作完成，因此必须先于 publisher 关闭/租约释放。
 */
class LocalSpeechRuntime internal constructor(
    private val backend: LocalSpeechBackend,
    private val validateModel: (AsrConfig) -> Unit,
    private val maximumSegmentSeconds: Int = 6,
) : Closeable {
    constructor(modelDirectory: File, threads: Int = 2, maximumSegmentSeconds: Int = 6) : this(
        LocalSherpaBackend(modelDirectory, threads.also { require(it > 0) }),
        { config ->
            val snapshot = ModelSnapshotJson.read(modelDirectory)
                ?: throw AsrEngineException("本地模型目录缺少安装快照")
            val model = config.model
            if (snapshot.installationId != model.installationId || snapshot.manifest.modelId != model.modelId ||
                snapshot.manifest.version != model.modelVersion || snapshot.manifest.sha256 != model.sha256
            ) throw AsrEngineException("本地模型安装身份与会话不一致")
        },
        maximumSegmentSeconds,
    )

    private val lock = Any()
    private val sessions = LinkedHashSet<Session>()
    private var closed = false

    init { require(maximumSegmentSeconds in 1..30) }

    fun newSession(
        sessionId: String,
        onText: (LocalSpeechSegment) -> Unit,
        onSpeaker: (LocalSpeakerSpan) -> Unit,
        onSpeakerFailure: (String) -> Unit,
    ): AsrEngine = synchronized(lock) {
        check(!closed) { "本地语音运行时已关闭" }
        require(sessionId.isNotBlank())
        Session(sessionId, onText, onSpeaker, onSpeakerFailure).also { sessions.add(it) }
    }

    override fun close() {
        val active = synchronized(lock) {
            if (closed) return
            closed = true
            sessions.toList()
        }
        var failure: Throwable? = null
        for (session in active) {
            try { session.close() } catch (error: Throwable) { if (failure == null) failure = error }
        }
        try { backend.close() } catch (error: Throwable) { if (failure == null) failure = error }
        failure?.let { throw it }
    }

    private inner class Session(
        private val id: String,
        private val onText: (LocalSpeechSegment) -> Unit,
        private val onSpeaker: (LocalSpeakerSpan) -> Unit,
        private val onSpeakerFailure: (String) -> Unit,
    ) : AsrEngine {
        private val inputLock = Any()
        private val speakerLock = Any()
        private val timeline = LocalAudioTimeline()
        private val tracker = LocalSpeakerTracker()
        private val revisions = AtomicLong()
        private val epoch = AtomicLong()
        private val executor = ThreadPoolExecutor(
            1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(4),
            { runnable -> Thread(runnable, "local-speaker-$id").apply { isDaemon = true } },
            ThreadPoolExecutor.AbortPolicy(),
        )
        private var config: AsrConfig? = null
        private var vad: LocalVad? = null
        private var segmenter: LocalSpeechSegmenter? = null
        private var stopped = false
        @Volatile private var speakerFailed = false
        private var previousEndMs: Long? = null

        override fun initialize(config: AsrConfig) = synchronized(inputLock) {
            check(!stopped) { "本地语音会话已关闭" }
            if (this.config != null) {
                if (this.config != config) throw AsrEngineException("会话配置不能改变")
                return@synchronized
            }
            if (config.sampleRate != SAMPLE_RATE) throw AsrEngineException("本地语音要求16k单声道PCM")
            validateModel(config)
            val detector = backend.newVad()
            vad = detector
            segmenter = LocalSpeechSegmenter(detector, maximumSegmentSeconds, ::publishSegment)
            this.config = config
        }

        override fun acceptPcm(frame: PcmFrame) = synchronized(inputLock) {
            requireSegmenter()
            if (frame.sessionId != id) throw AsrEngineException("PCM属于其他会话")
            if (frame.sampleRate != SAMPLE_RATE) throw AsrEngineException("PCM必须先连续重采样为16k")
            val previous = previousEndMs
            // GAP 应显式 discard；仍防止调用方漏掉边界而将两段音频拼接。
            if (previous != null && kotlin.math.abs(frame.capturedStartMs - previous) > 1) discardPendingAudio()
            val start = timeline.samples
            timeline.add(frame)
            val current = requireSegmenter()
            current.accept(frame.samples, frame.offset, frame.length, start)
            previousEndMs = frame.capturedStartMs + frame.length * 1000L / SAMPLE_RATE
            timeline.discardBefore(current.retainedStart)
        }

        override fun flushSegment() = synchronized(inputLock) {
            requireSegmenter().flush()
            timeline.clear()
            previousEndMs = null
        }

        /** 过载丢弃未解码音频与旧声纹任务，不跨 GAP 拼接，不重置匿名身份。 */
        override fun discardPendingAudio() = synchronized(inputLock) {
            requireSegmenter()
            synchronized(speakerLock) { epoch.incrementAndGet() }
            executor.queue.clear()
            val detector = vad!!
            detector.reset()
            segmenter = LocalSpeechSegmenter(detector, maximumSegmentSeconds, ::publishSegment)
            timeline.clear()
            previousEndMs = null
        }

        override fun close() {
            var failure: Throwable? = null
            synchronized(inputLock) {
                if (stopped) return
                try { segmenter?.flush() } catch (error: Throwable) { failure = error }
                stopped = true
                try { vad?.close() } catch (error: Throwable) { if (failure == null) failure = error }
                vad = null
                segmenter = null
                timeline.clear()
                executor.shutdown()
            }
            // 队列最多四段，不能先关闭 publisher 再任由声纹回调到达。
            var interrupted = false
            while (!executor.isTerminated) {
                try { executor.awaitTermination(Long.MAX_VALUE, TimeUnit.NANOSECONDS) }
                catch (_: InterruptedException) { interrupted = true }
            }
            if (interrupted) Thread.currentThread().interrupt()
            synchronized(lock) { sessions.remove(this) }
            failure?.let { throw it }
        }

        private fun requireSegmenter(): LocalSpeechSegmenter {
            if (stopped) throw AsrEngineException("本地语音会话已关闭")
            return segmenter ?: throw AsrEngineException("本地语音会话尚未初始化")
        }

        private fun publishSegment(start: Long, samples: FloatArray) {
            val first = timeline.time(start)
            val last = timeline.time(start + samples.size, end = true)
            val text = backend.recognize(samples)
            if (text.isNotBlank()) onText(LocalSpeechSegment(text, first.first, last.first, first.second, last.second))
            val generation = epoch.get()
            // 所有区间先可见为待确认；短句、排队溢出或推理失败绝不凭空分人。
            val windows = ArrayList<SpeakerWindow>()
            var offset = 0
            while (offset < samples.size) {
                val count = minOf(SPEAKER_WINDOW, samples.size - offset)
                val from = timeline.time(start + offset).first
                val to = timeline.time(start + offset + count, end = true).first
                val window = SpeakerWindow(offset, count, from, to)
                windows.add(window)
                publishSpeaker(window, null, "PENDING", null, generation)
                offset += count
            }
            if (speakerFailed || windows.none { it.length >= SPEAKER_WINDOW }) return
            try {
                executor.execute {
                    try {
                        for (window in windows) {
                            if (epoch.get() != generation || speakerFailed) break
                            if (window.length < SPEAKER_WINDOW) continue
                            val middle = window.offset + window.length / 2
                            val left = backend.embedding(samples.copyOfRange(window.offset, middle))
                            val right = backend.embedding(samples.copyOfRange(middle, window.offset + window.length))
                            if (left == null || right == null) continue
                            // 独立窗口内变化检测：混合/转换窗口保持待确认，不把整段硬贴一个人。
                            if (LocalSpeakerTracker.cosine(left, right) < 0.65) continue
                            if (left.size != right.size) continue
                            val combined = FloatArray(left.size) { (left[it] + right[it]) * 0.5f }
                            synchronized(speakerLock) {
                                if (epoch.get() == generation) {
                                    val match = tracker.assign(combined)
                                    publishSpeaker(window, match.id, if (match.id == null) "PENDING" else "CONFIRMED", match.similarity, generation)
                                }
                            }
                        }
                    } catch (error: Throwable) {
                        speakerFailed = true
                        reportSpeakerFailure("声纹推理不可用，文字与录音继续：${error.message ?: error.javaClass.simpleName}")
                    }
                }
            } catch (_: RejectedExecutionException) {
                reportSpeakerFailure("声纹处理积压，本段保留待确认，文字与录音继续")
            }
        }

        private fun publishSpeaker(window: SpeakerWindow, speakerId: String?, status: String, confidence: Double?, generation: Long) {
            synchronized(speakerLock) {
                if (epoch.get() != generation) return
                try {
                    onSpeaker(LocalSpeakerSpan(window.from, window.to, speakerId, status, revisions.incrementAndGet(), confidence))
                } catch (error: Throwable) {
                    reportSpeakerFailure("说话人事件交付失败：${error.message ?: error.javaClass.simpleName}")
                }
            }
        }

        private fun reportSpeakerFailure(message: String) {
            try { onSpeakerFailure(message) } catch (_: Throwable) {
                // speaker 消费者失败也不能逆向终止录音/文字。
            }
        }
    }

    private data class SpeakerWindow(val offset: Int, val length: Int, val from: Long, val to: Long)
    private companion object { const val SPEAKER_WINDOW = SAMPLE_RATE * 3 / 2 }
}
