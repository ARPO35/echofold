package com.echofold.capture.service

import com.echofold.capture.command.RecordingCommandType
import com.echofold.core.model.SessionStatus
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** 锁定服务主线程的前台提升边界：只有合法 START 与已打开暂停会话的 RESUME 才占用麦克风前台。 */
class ForegroundPromotionTest {
    @Test
    fun `START 未在前台时需要提升`() {
        assertTrue(ForegroundPromotion.requires(false, RecordingCommandType.START, null, SessionStatus.IDLE))
    }

    @Test
    fun `已经处于前台时 START 和 RESUME 都不再提升`() {
        assertFalse(ForegroundPromotion.requires(true, RecordingCommandType.START, null, SessionStatus.IDLE))
        assertFalse(ForegroundPromotion.requires(true, RecordingCommandType.RESUME, "session-a", SessionStatus.PAUSED))
    }

    @Test
    fun `已打开暂停会话的 RESUME 需要在后台存活服务上提升`() {
        assertTrue(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.PAUSED))
    }

    @Test
    fun `非法 RESUME 状态不提升前台`() {
        // 无会话的 IDLE RESUME（例如服务被重建后直接发来 RESUME）不得留下前台空壳。
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, null, SessionStatus.IDLE))
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.IDLE))
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.RECORDING))
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.FAILED))
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.STOPPING))
        assertFalse(ForegroundPromotion.requires(false, RecordingCommandType.RESUME, "session-a", SessionStatus.LOW_STORAGE_PAUSED))
    }

    @Test
    fun `OPEN PAUSE STOP 永不由服务主动提升前台`() {
        RecordingCommandType.entries.filter {
            it != RecordingCommandType.START && it != RecordingCommandType.RESUME
        }.forEach { type ->
            assertFalse(ForegroundPromotion.requires(false, type, "session-a", SessionStatus.PAUSED))
        }
    }
}
