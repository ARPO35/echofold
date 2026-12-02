package com.echofold.capture.service

import com.echofold.capture.command.RecordingCommandType
import com.echofold.core.model.SessionStatus

/**
 * 前台提升判定：`START` 与已打开暂停会话的合法 `RESUME` 才允许占用麦克风前台。
 *
 * 独立成纯 Kotlin 判定，既让服务主线程在调度管线前明确“是否必须先 `startForeground`”，
 * 也避免把非法 IDLE `RESUME` 提成没有会话的前台空壳。状态来自服务线程安全快照。
 */
internal object ForegroundPromotion {
    /**
     * @param ready 服务当前是否已经处于麦克风前台
     * @param type 本次命令类型
     * @param sessionId 最近一次已发布的会话身份；无会话为 `null`
     * @param status 最近一次已发布的会话状态
     */
    fun requires(
        ready: Boolean,
        type: RecordingCommandType,
        sessionId: String?,
        status: SessionStatus,
    ): Boolean = when (type) {
        // START 由服务自建会话，尚未有快照；只要前台未就绪就按 START 原语义提升。
        RecordingCommandType.START -> !ready
        // RESUME 只能续已打开而暂停的会话；IDLE/失败/无会话一律不提升。
        RecordingCommandType.RESUME -> !ready && sessionId != null && status == SessionStatus.PAUSED
        else -> false
    }
}
