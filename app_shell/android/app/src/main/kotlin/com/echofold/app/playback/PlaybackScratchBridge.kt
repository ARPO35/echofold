package com.echofold.app.playback

import android.content.Context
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
 * 搓碟与波形解码方法通道。
 *
 * 通道名 `com.echofold.app/playback_scratch`，与 Dart `MethodChannelScratchAudio` 对齐。
 * 所有解码/停止操作在单线程串行执行，避免拖动事件堆积成并发 seek；位置/速率更新
 * 只写 volatile，音频线程自取最新值。会话读租约与删除/同会话录音互斥。
 *
 * 注册（由 SessionResume 写入 MainActivity）：
 * ```
 * private lateinit var playbackScratch: PlaybackScratchBridge
 * ...
 * playbackScratch = PlaybackScratchBridge(applicationContext)
 * playbackScratch.attach(messenger)
 * ...
 * // onDestroy
 * if (::playbackScratch.isInitialized) playbackScratch.close()
 * ```
 */
class PlaybackScratchBridge(private val context: Context) : MethodChannel.MethodCallHandler, AutoCloseable {
    companion object {
        const val CHANNEL = "com.echofold.app/playback_scratch"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-playback-scratch").apply { isDaemon = true }
    }
    // 长块波形解码单独串行，避免把 PlaybackController.exit 的 scratch.stop 排在解码后面。
    private val waveformWorker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "echofold-playback-waveform").apply { isDaemon = true }
    }
    private val player = ScratchPlayer()

    @Volatile private var lease: AutoCloseable? = null

    fun attach(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "scratch.start" -> handleStart(call, result)
            "scratch.rate" -> {
                player.setRate(
                    call.argument<Int>("gestureId") ?: 0,
                    call.argument<Double>("rate") ?: 0.0,
                    call.argument<Boolean>("smoothing") ?: true,
                )
                result.success(emptyMap<String, Any?>())
            }
            "scratch.seek" -> {
                player.seekTo(
                    call.argument<Int>("gestureId") ?: 0,
                    call.argument<Int>("positionMs") ?: 0,
                )
                result.success(emptyMap<String, Any?>())
            }
            "scratch.release" -> submit(result) {
                val gestureId = call.argument<Int>("gestureId") ?: 0
                val position = player.release(
                    gestureId = gestureId,
                    tapeStopMs = call.argument<Int>("tapeStopMs") ?: 0,
                    easing = TapeStopEasing.fromWire(call.argument<String>("easing")),
                )
                if (player.activeGestureId() == gestureId) releaseLease()
                mapOf("positionMs" to position)
            }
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
        val smoothing = call.argument<Boolean>("smoothing") ?: true
        val segments = parseSegments(call)
        if (segments.isEmpty()) {
            result.error("INVALID_ARGUMENT", "缺少可播放音频片段", null)
            return
        }
        submit(result) {
            acquireLease(sessionId)
            try {
                val window = PcmWindowDecoder().decodeSegments(segments, positionMs.toLong())
                if (window.samples.isEmpty() || window.durationMs <= 0) {
                    throw ScratchUnavailable("DECODE_EMPTY", "该位置没有可解码的音频")
                }
                val windowStart = window.startMs.toInt()
                val windowEnd = (window.startMs + window.durationMs).toInt()
                val clamped = positionMs.coerceIn(windowStart, windowEnd)
                val started = player.start(gestureId, window, clamped, rate, smoothing)
                if (!started) {
                    throw ScratchUnavailable("PLAYBACK_UNAVAILABLE", "设备音频输出无法启动")
                }
                mapOf(
                    "positionMs" to clamped,
                    "windowStartMs" to windowStart,
                    "windowEndMs" to windowEnd,
                )
            } catch (error: Throwable) {
                // 启动/解码失败必须立即归还读租约，不能让会话被旧手势占住。
                releaseLease()
                throw error
            }
        }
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
            val ownLease = if (sessionId.isNotBlank()) {
                SessionAccess.beginPlaybackRead(sessionId)
            } else {
                null
            }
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
    }

    private fun safeSuccess(result: MethodChannel.Result, value: Map<String, Any?>) {
        try {
            result.success(value)
        } catch (_: Exception) {
            // Activity 已销毁。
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