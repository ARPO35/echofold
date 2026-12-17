package com.echofold.asr.engine

import com.echofold.core.asr.engine.AsrConfig
import com.echofold.core.asr.engine.AsrEngine
import com.echofold.core.asr.engine.PcmFrame

/** 支持进程内复用的引擎：同一配置下可重置识别流而不重建权重。 */
interface ReusableAsrEngine : AsrEngine {
    /** 清空识别流与 partial/final 去重状态；权重保留。 */
    fun resetStream()
}

/** 单个共享引擎的文本回调路由点；会话接管/释放时切换，无会话时丢弃文本。 */
class SharedEngineCallbacks {
    @Volatile var onFinalText: (String) -> Unit = {}
    @Volatile var onPartialText: (String) -> Unit = {}
}

/**
 * 进程内共享引擎池：同一已安装模型与相同 [AsrConfig] 复用已创建并初始化的引擎实例。
 * 重建只发生在显式 [invalidate]、同一安装换用不同 [AsrConfig] 或进程重启；
 * 会话结束只减引用，空闲条目（引用为 0）持续保留供后续会话复用。
 */
class SharedAsrEnginePool(private val loader: (AsrConfig, SharedEngineCallbacks) -> AsrEngine) {
    private class Entry(
        val config: AsrConfig,
        val engine: AsrEngine,
        val callbacks: SharedEngineCallbacks,
    ) {
        var refs = 0
        var stale = false
        /** 序列化进入共享识别器，禁止重叠会话并发访问同一 stream。 */
        val accessLock = Any()
    }

    private val lock = Any()
    private val entries = HashMap<String, Entry>()

    @Volatile
    var rebuildReason: String? = null
        private set

    /** 预热：为当前配置创建并初始化引擎，引用为 0；已有相同配置的可用条目时为空操作。 */
    fun warmup(config: AsrConfig) {
        synchronized(lock) {
            entries[config.model.installationId]?.takeIf { !it.stale && it.config == config } ?: load(config)
        }
    }

    /** 取得会话绑定的引擎句柄；命中缓存时复用权重并重置识别流。 */
    fun acquire(
        config: AsrConfig,
        onFinalText: (String) -> Unit,
        onPartialText: (String) -> Unit,
    ): AsrEngine {
        val entry = synchronized(lock) {
            val existing = entries[config.model.installationId]
            val target = existing?.takeIf { !it.stale && it.config == config } ?: load(config)
            target.refs += 1
            target
        }
        try {
            (entry.engine as? ReusableAsrEngine)?.resetStream()
        } catch (error: Throwable) {
            discardRef(entry)
            throw error
        }
        entry.callbacks.onFinalText = onFinalText
        entry.callbacks.onPartialText = onPartialText
        return SessionHandle(entry)
    }

    /** 显式失效：销毁全部空闲条目，在用条目标记 stale 于最后引用释放时销毁。 */
    fun invalidate(reason: String) {
        val toClose = mutableListOf<AsrEngine>()
        synchronized(lock) {
            rebuildReason = reason
            val iterator = entries.iterator()
            while (iterator.hasNext()) {
                val entry = iterator.next().value
                if (entry.refs == 0) {
                    toClose += entry.engine
                    iterator.remove()
                } else {
                    entry.stale = true
                }
            }
        }
        toClose.forEach { closeQuietly(it) }
    }

    private fun load(config: AsrConfig): Entry {
        val id = config.model.installationId
        val existing = entries[id]
        val callbacks = SharedEngineCallbacks()
        val engine = loader(config, callbacks)
        val entry = Entry(config, engine, callbacks)
        if (existing != null) {
            entries.remove(id)
            if (existing.refs > 0) existing.stale = true else closeQuietly(existing.engine)
        }
        entries[id] = entry
        return entry
    }

    private fun discardRef(entry: Entry) {
        var close = false
        synchronized(lock) {
            entry.refs -= 1
            close = entry.refs == 0 &&
                (entry.stale || entries[entry.config.model.installationId] !== entry)
        }
        if (close) closeQuietly(entry.engine)
    }

    private fun closeQuietly(engine: AsrEngine) {
        try {
            engine.close()
        } catch (_: Exception) {
            // 销毁失效权重没有可恢复动作；不阻断后续加载。
        }
    }

    private inner class SessionHandle(private val entry: Entry) : AsrEngine {
        override fun initialize(config: AsrConfig) = entry.engine.initialize(config)
        override fun acceptPcm(frame: PcmFrame) = synchronized(entry.accessLock) { entry.engine.acceptPcm(frame) }
        override fun flushSegment() = synchronized(entry.accessLock) { entry.engine.flushSegment() }
        override fun close() = this@SharedAsrEnginePool.discardRef(entry)
    }
}
