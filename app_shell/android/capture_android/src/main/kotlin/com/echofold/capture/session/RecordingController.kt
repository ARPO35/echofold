package com.echofold.capture.session

import com.echofold.capture.command.RecordingCommand
import com.echofold.capture.command.RecordingCommandResult
import com.echofold.capture.command.RecordingCommandType
import com.echofold.capture.command.RecordingError
import com.echofold.core.model.DispatchState
import com.echofold.core.model.SessionStatus

/** 录音状态机依赖的设备侧条件；JVM 单测用 fake 注入。 */
interface RecordingEnvironment {
    fun hasMicrophonePermission(): Boolean
    fun canStartForeground(): Boolean
    fun acquirePipeline(): Boolean
    fun pausePipeline()
    fun resumePipeline()
    fun releasePipeline()
}

/**
 * 录音命令状态机：START 只有权限、前台、管线全部成功后才进入 RECORDING；
 * 非法状态返回 ILLEGAL_STATE，重复命令由命令总线按 commandId 去重。
 */
class RecordingController(private val environment: RecordingEnvironment) {
    var status: SessionStatus = SessionStatus.IDLE
        private set
    var dispatchState: DispatchState = DispatchState.RUNNING
        private set

    fun handle(command: RecordingCommand): RecordingCommandResult {
        return try {
            when (command.type) {
                RecordingCommandType.START -> start(command)
                RecordingCommandType.OPEN -> open(command)
                RecordingCommandType.PAUSE -> pause(command)
                RecordingCommandType.RESUME -> resume(command)
                RecordingCommandType.STOP -> stop(command)
            }
        } catch (error: Exception) {
            reportFailure()
            throw error
        }
    }

    fun reportFailure() {
        status = SessionStatus.FAILED
        dispatchState = DispatchState.BLOCKED
    }

    fun reportStartupFailure() {
        status = SessionStatus.IDLE
        dispatchState = DispatchState.BLOCKED
    }

    /** 续录运行时失败保留可续录暂停，不把已存会话降成 FAILED。 */
    fun restorePausedAfterResumeFailure() {
        if (status == SessionStatus.FAILED) {
            status = SessionStatus.PAUSED
            dispatchState = DispatchState.RUNNING
        }
    }

    fun release() {
        if (status == SessionStatus.IDLE) return
        environment.releasePipeline()
        status = SessionStatus.IDLE
        dispatchState = DispatchState.RUNNING
    }

    private fun start(command: RecordingCommand): RecordingCommandResult {
        when (status) {
            SessionStatus.RECORDING, SessionStatus.PAUSED -> return accepted(command, status)
            SessionStatus.STOPPING, SessionStatus.FAILED, SessionStatus.LOW_STORAGE_PAUSED ->
                return rejected(command, RecordingError.ILLEGAL_STATE)
            else -> Unit
        }
        if (!environment.hasMicrophonePermission()) {
            return rejected(command, RecordingError.MIC_PERMISSION_DENIED)
        }
        if (!environment.canStartForeground()) {
            return rejected(command, RecordingError.FOREGROUND_UNAVAILABLE)
        }
        if (!environment.acquirePipeline()) {
            return rejected(command, RecordingError.PIPELINE_UNAVAILABLE)
        }
        status = SessionStatus.RECORDING
        dispatchState = DispatchState.RUNNING
        return accepted(command, status)
    }

    /** 打开旧会话只进入可续录暂停；首次 RESUME 才建管线。 */
    private fun open(command: RecordingCommand): RecordingCommandResult {
        if (status != SessionStatus.IDLE) return rejected(command, RecordingError.ILLEGAL_STATE)
        status = SessionStatus.PAUSED
        dispatchState = DispatchState.RUNNING
        return accepted(command, status)
    }

    private fun pause(command: RecordingCommand): RecordingCommandResult {
        when (status) {
            SessionStatus.PAUSED -> return accepted(command, status)
            SessionStatus.RECORDING -> {
                environment.pausePipeline()
                status = SessionStatus.PAUSED
                return accepted(command, status)
            }
            else -> return rejected(command, RecordingError.ILLEGAL_STATE)
        }
    }

    private fun resume(command: RecordingCommand): RecordingCommandResult {
        when (status) {
            SessionStatus.RECORDING -> return accepted(command, status)
            SessionStatus.PAUSED -> Unit
            else -> return rejected(command, RecordingError.ILLEGAL_STATE)
        }
        // 暂停期间权限可能被撤销，继续前必须重新确认。
        if (!environment.hasMicrophonePermission()) {
            return rejected(command, RecordingError.MIC_PERMISSION_DENIED)
        }
        if (!environment.canStartForeground()) {
            return rejected(command, RecordingError.FOREGROUND_UNAVAILABLE)
        }
        environment.resumePipeline()
        status = SessionStatus.RECORDING
        dispatchState = DispatchState.RUNNING
        return accepted(command, status)
    }

    private fun stop(command: RecordingCommand): RecordingCommandResult {
        if (status == SessionStatus.IDLE) return accepted(command, status)
        status = SessionStatus.STOPPING
        environment.releasePipeline()
        status = SessionStatus.IDLE
        dispatchState = DispatchState.RUNNING
        return accepted(command, status)
    }

    private fun accepted(command: RecordingCommand, resulting: SessionStatus) =
        RecordingCommandResult(command.commandId, command.type, accepted = true, status = resulting)

    private fun rejected(command: RecordingCommand, error: RecordingError) =
        RecordingCommandResult(
            commandId = command.commandId,
            type = command.type,
            accepted = false,
            status = status,
            error = error,
        )
}
