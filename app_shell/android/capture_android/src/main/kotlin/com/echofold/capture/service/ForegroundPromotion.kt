package com.echofold.capture.service

import com.echofold.capture.command.RecordingCommandType
import com.echofold.core.model.SessionStatus

/** 前台提升判定：只有 START 与已打开暂停会话的合法 RESUME 才占用麦克风前台。 */
internal object ForegroundPromotion {
    fun requires(
        ready: Boolean,
        type: RecordingCommandType,
        sessionId: String?,
        status: SessionStatus,
    ): Boolean = when (type) {
        RecordingCommandType.START -> !ready
        RecordingCommandType.RESUME -> !ready && sessionId != null && status == SessionStatus.PAUSED
        else -> false
    }
}
