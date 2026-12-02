package com.echofold.capture.service

/**
 * 会话访问冲突：`code` 直接作为平台通道错误码返回（目前只有 `SESSION_ACTIVE`）。
 */
class SessionAccessException(val code: String, message: String) : Exception(message)

/**
 * 录音、播放/导出与删除共用的进程内访问闸门。
 *
 * 录音启停由前台服务在它自己的串行命令线程上标记活动会话；删除与导出在 Activity 侧调用。
 * 两侧共用同一把锁，保证“删除开始时不会有并发录音启动”“导出持租约期间不能删除”这类判定
 * 在同一临界区内完成。锁只覆盖判定与登记，实际文件/编码 IO 在锁外执行。
 *
 * 读租约（播放/导出）只与同一会话的删除互斥；普通读取仍拒绝活动录音，播放读取只在
 * 同一会话已暂停时放开已封存块。不同会话互不影响。
 */
object SessionAccess {
    private val lock = Any()
    private var recordingSessionId: String? = null
    /** 当前录音会话是否已暂停；暂停时只放开已封存块的播放读取，导出与删除仍互斥。 */
    private var recordingPaused = false
    private val readLeases = LinkedHashMap<String, Int>()
    private val deleting = LinkedHashSet<String>()

    /** 录音开始时登记活动会话；重复登记同一会话幂等，并清除上一次的暂停标记。 */
    fun beginRecording(sessionId: String) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        synchronized(lock) {
            if (sessionId in deleting) {
                throw SessionAccessException("SESSION_ACTIVE", "该会话正在删除，不能开始录音：$sessionId")
            }
            recordingSessionId = sessionId
            recordingPaused = false
        }
    }

    /** 录音结束（停止回 IDLE、启动失败或服务销毁）后释放登记与暂停标记；只释放匹配的会话。 */
    fun endRecording(sessionId: String) {
        synchronized(lock) {
            if (recordingSessionId == sessionId) {
                recordingSessionId = null
                recordingPaused = false
            }
        }
    }

    /**
     * 标记当前录音会话是否处于暂停。
     *
     * 只对正在登记的同一会话生效；`RESUME` 真正续录前必须清除，暂停判定一旦过期就会
     * 让播放读到正在追加的块。调用方需在录音锁内语义下使用（服务串行命令线程）。
     */
    fun setRecordingPaused(sessionId: String, paused: Boolean) {
        synchronized(lock) {
            if (recordingSessionId == sessionId) recordingPaused = paused
        }
    }

    /** 当前处于录音/暂停/失败保留态的活动会话；无活动会话返回 `null`。 */
    fun activeRecordingSessionId(): String? = synchronized(lock) { recordingSessionId }

    fun isRecording(): Boolean = activeRecordingSessionId() != null

    /**
     * 取得短期读租约（回听/导出）。
     *
     * @throws SessionAccessException `SESSION_ACTIVE`：同一会话正在录音或删除
     */
    fun beginRead(sessionId: String): ReadLease {
        synchronized(lock) {
            if (recordingSessionId == sessionId) {
                throw SessionAccessException("SESSION_ACTIVE", "录音进行中，不能播放或导出：$sessionId")
            }
            if (sessionId in deleting) {
                throw SessionAccessException("SESSION_ACTIVE", "会话正在删除，不能播放或导出：$sessionId")
            }
            readLeases[sessionId] = (readLeases[sessionId] ?: 0) + 1
        }
        return ReadLease(sessionId)
    }

    /**
     * 取得暂停录音的短期播放读租约。
     *
     * 只放开“同一会话已暂停”的读取：录音停止写入、已封存块不可变，播放读不会与采集竞争。
     * 仍拒绝正在录音（未暂停）的会话与删除中的会话；调用方必须只让租约指向已封存块，
     * 续录会创建新块而不会改写旧块，因此读取期间无需等待恢复。
     *
     * @throws SessionAccessException `SESSION_ACTIVE`：同一会话仍在录音或正在删除
     */
    fun beginPlaybackRead(sessionId: String): ReadLease {
        synchronized(lock) {
            if (recordingSessionId == sessionId && !recordingPaused) {
                throw SessionAccessException("SESSION_ACTIVE", "录音进行中，不能播放：$sessionId")
            }
            if (sessionId in deleting) {
                throw SessionAccessException("SESSION_ACTIVE", "会话正在删除，不能播放：$sessionId")
            }
            readLeases[sessionId] = (readLeases[sessionId] ?: 0) + 1
        }
        return ReadLease(sessionId)
    }

    /**
     * 登记删除：与同一会话的录音、读租约互斥。
     *
     * @throws SessionAccessException `SESSION_ACTIVE`：录音/播放/导出/另一个删除正在进行
     */
    fun beginDelete(sessionId: String) {
        require(sessionId.isNotBlank()) { "sessionId 不能为空白字符串" }
        synchronized(lock) {
            if (recordingSessionId == sessionId) {
                throw SessionAccessException("SESSION_ACTIVE", "录音进行中，不能删除：$sessionId")
            }
            if ((readLeases[sessionId] ?: 0) > 0) {
                throw SessionAccessException("SESSION_ACTIVE", "会话正在播放或导出，不能删除：$sessionId")
            }
            if (!deleting.add(sessionId)) {
                throw SessionAccessException("SESSION_ACTIVE", "会话删除正在进行：$sessionId")
            }
        }
    }

    fun endDelete(sessionId: String) {
        synchronized(lock) { deleting.remove(sessionId) }
    }

    fun isDeleting(sessionId: String): Boolean = synchronized(lock) { sessionId in deleting }

    fun readLeaseCount(sessionId: String): Int = synchronized(lock) { readLeases[sessionId] ?: 0 }

    /** 读租约句柄；重复 close 幂等。 */
    class ReadLease internal constructor(private val sessionId: String) : AutoCloseable {
        private var closed = false

        override fun close() {
            synchronized(this) {
                if (closed) return
                closed = true
            }
            synchronized(lock) {
                val count = readLeases[sessionId] ?: return
                if (count <= 1) readLeases.remove(sessionId) else readLeases[sessionId] = count - 1
            }
        }
    }
}