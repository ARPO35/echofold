package com.echofold.app.playback

import android.os.Handler
import android.os.Looper
import com.echofold.capture.service.SessionAccess
import com.echofold.capture.service.SessionAccessException
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * 搓碟与波形解码方法通道 `com.echofold.app/playback_scratch`。
 * start/stop/dispose 与波形解码在各自单线程串行执行；drag/transition/position 只读写易失状态。
 * 会话读租约从 start 持续到 stop/dispose。
 */
class PlaybackScratchBridge : MethodChannel.MethodCallHandler, AutoCloseable {
    companion object {
        const val CHANNEL = "com.echofold.app/playback_scratch"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-playback-scratch").apply { isDaemon = true }
    }
    private val waveformWorker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-playback-waveform").apply { isDaemon = true }
    }
    private val player = ScratchPlayer()

    @Volatile private var lease: AutoCloseable? = null
    @Volatile private var leaseToken: Int = 0

    init {
        player.onTerminated = { token -> mainHandler.post { if (leaseToken == token) releaseLease() } }
    }

    fun attach(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "scratch.start" -> handleStart(call, result)
            "scratch.drag" -> {
                player.drag(
                    call.argument<Int>("gestureId") ?: 0,
                    call.argument<Int>("positionMs") ?: 0,
                    call.argument<Int>("inertiaMs") ?: 100,
                )
                result.success(emptyMap<String, Any?>())
            }
            "scratch.transition" -> handleTransition(call, result)
            "scratch.stop", "scratch.dispose" -> submit(result) {
                val gestureId = call.argument<Int>("gestureId")
                val current = player.activeGestureId()
                val position = player.stop(gestureId)
                if (gestureId == null || gestureId == current) releaseLease()
                mapOf("positionMs" to position)
            }
            "scratch.position" -> result.success(
                mapOf("positionMs" to player.positionMs(call.argument<Int>("gestureId"))),
            )
            "waveform.chunk" -> handleWaveform(call, result)
            else -> result.notImplemented()
        }
    }

    override fun close() {
        player.close()
        releaseLease()
        worker.shutdownNow()
        waveformWorker.shutdownNow()
    }

    private fun handleStart(call: MethodCall, result: MethodChannel.Result) {
        val gestureId = call.argument<Int>("gestureId") ?: 0
        val sessionId = call.argument<String>("sessionId").orEmpty()
        val positionMs = call.argument<Int>("positionMs") ?: 0
        val rate = call.argument<Double>("rate") ?: 0.0
        val segments = parseSegments(call)
        if (segments.isEmpty()) {
            result.error("INVALID_ARGUMENT", "缺少可播放音频片段", null)
            return
        }
        submit(result) {
            acquireLease(sessionId)
            leaseToken = gestureId
            try {
                val started = player.start(gestureId, segments, positionMs, rate)
                    ?: throw ScratchUnavailable("PLAYBACK_UNAVAILABLE", "设备音频输出无法启动或该位置无音频")
                mapOf(
                    "positionMs" to started.positionMs,
                    "windowStartMs" to started.windowStartMs,
                    "windowEndMs" to started.windowEndMs,
                )
            } catch (error: Throwable) {
                releaseLease()
                throw error
            }
        }
    }

    private fun handleTransition(call: MethodCall, result: MethodChannel.Result) {
        val gestureId = call.argument<Int>("gestureId") ?: 0
        val targetRate = call.argument<Double>("targetRate") ?: 0.0
        val durationMs = call.argument<Int>("durationMs") ?: 0
        if (!player.transition(gestureId, targetRate, durationMs) || durationMs <= 0) {
            result.success(mapOf("positionMs" to player.positionMs(gestureId)))
            return
        }
        val deadlineNanos = System.nanoTime() + (durationMs.toLong() + 2_000L) * 1_000_000L
        pollTransition(gestureId, deadlineNanos, result)
    }

    private fun pollTransition(gestureId: Int, deadlineNanos: Long, result: MethodChannel.Result) {
        mainHandler.postDelayed({
            if (!player.transitionRunning(gestureId) || System.nanoTime() > deadlineNanos) {
                safeSuccess(result, mapOf("positionMs" to player.positionMs(gestureId)))
            } else {
                pollTransition(gestureId, deadlineNanos, result)
            }
        }, 8L)
    }

    private fun parseSegments(call: MethodCall): List<ScratchSegment> {
        val arguments = call.arguments as? Map<*, *> ?: return emptyList()
        val raw = arguments["segments"] as? List<*> ?: return emptyList()
        return raw.mapNotNull { item ->
            val map = item as? Map<*, *> ?: return@mapNotNull null
            val path = map["path"] as? String ?: return@mapNotNull null
            val start = (map["sessionStartMs"] as? Number)?.toLong() ?: return@mapNotNull null
            val end = (map["sessionEndMs"] as? Number)?.toLong() ?: return@mapNotNull null
            val startMs = (map["startMs"] as? Number)?.toLong() ?: 0L
            if (end <= start) null else ScratchSegment(path, start, end, startMs)
        }
    }

    private fun handleWaveform(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val sessionId = call.argument<String>("sessionId").orEmpty()
        val intervalMs = call.argument<Int>("intervalMs") ?: 40
        if (path.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "缺少音频路径", null)
            return
        }
        submit(result, waveformWorker) {
            val ownLease = if (sessionId.isNotBlank()) SessionAccess.beginPlaybackRead(sessionId) else null
            try {
                if (!File(path).isFile) throw ScratchUnavailable("FILE_MISSING", "音频文件不存在")
                val points = ChunkWaveformDecoder().decode(path, intervalMs)
                mapOf(
                    "sampleRate" to 0,
                    "points" to points.map {
                        mapOf(
                            "offsetMs" to it.offsetMs,
                            "endOffsetMs" to it.endOffsetMs,
                            "rms" to it.rms,
                            "peak" to it.peak,
                        )
                    },
                )
            } finally {
                ownLease?.close()
            }
        }
    }

    private fun submit(
        result: MethodChannel.Result,
        executor: ExecutorService = worker,
        block: () -> Map<String, Any?>,
    ) {
        try {
            executor.execute {
                val outcome = runCatching(block)
                mainHandler.post {
                    outcome.fold(
                        { value -> safeSuccess(result, value) },
                        { error ->
                            val code = when (error) {
                                is ScratchUnavailable -> error.code
                                is SessionAccessException -> error.code
                                is IllegalArgumentException -> "INVALID_ARGUMENT"
                                else -> "SCRATCH_FAILED"
                            }
                            safeError(result, code, error.message ?: "搓碟处理失败")
                        },
                    )
                }
            }
        } catch (_: RejectedExecutionException) {
            safeError(result, "SCRATCH_UNAVAILABLE", "播放通道已关闭")
        }
    }

    private fun acquireLease(sessionId: String) {
        if (sessionId.isBlank()) return
        releaseLease()
        lease = SessionAccess.beginPlaybackRead(sessionId)
    }

    private fun releaseLease() {
        try {
            lease?.close()
        } catch (_: Exception) {
        }
        lease = null
        leaseToken = 0
    }

    private fun safeSuccess(result: MethodChannel.Result, value: Map<String, Any?>) {
        try {
            result.success(value)
        } catch (_: Exception) {
        }
    }

    private fun safeError(result: MethodChannel.Result, code: String, message: String) {
        try {
            result.error(code, message, null)
        } catch (_: Exception) {
        }
    }

    private class ScratchUnavailable(val code: String, message: String) : Exception(message)
}
