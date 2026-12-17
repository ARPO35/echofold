package com.echofold.app

import com.echofold.asr.repository.InstallationState
import com.echofold.asr.repository.InstalledModel
import com.echofold.asr.repository.ModelIndexStore
import com.echofold.asr.repository.ModelRepository

/** 模型生命周期操作失败；`code` 直接作为平台通道错误码返回。 */
internal class ModelOperationException(val code: String, message: String) : Exception(message)

/**
 * 模型生命周期：状态组装、删除、回滚与重试策略。
 * 删除先 pending-delete 并禁止新租约；回滚只接受兼容安装；活动会话期间拒绝切换。
 */
internal class ModelLifecycle(
    private val repository: ModelRepository,
    private val indexStore: ModelIndexStore,
    private val warmState: ModelWarmupState,
    private val modelId: String,
    private val modelVersion: String,
    private val runtime: () -> RuntimeView,
    private val activeSessions: () -> Int,
    private val invalidateEngine: (String) -> Unit,
    private val warmup: () -> Unit,
) {
    data class RuntimeView(val loadedInstallationId: String?, val generation: Int, val rebuildReason: String)

    fun compatible(model: InstalledModel): Boolean =
        model.modelId == modelId && model.modelVersion == modelVersion

    fun readiness(selected: InstalledModel?): Map<String, Any?> {
        val compatibleSelected = selected?.takeIf(::compatible)
        val currentRuntime = runtime()
        val failure = warmState.failure()
        return mapOf(
            "ready" to (compatibleSelected != null && warmState.readyInstallationId() == compatibleSelected.installationId),
            "preparing" to warmState.isLoading,
            "failure" to failure?.let { mapOf("installationId" to it.installationId, "message" to it.message) },
            "runtimeGeneration" to currentRuntime.generation,
            "runtimeLoadedInstallationId" to currentRuntime.loadedInstallationId,
            "rebuildReason" to currentRuntime.rebuildReason,
        )
    }

    fun modelEntry(model: InstalledModel, selected: InstalledModel?): Map<String, Any?> {
        val count = repository.leaseManager().refCount(model.installationId)
        return mapOf(
            "installationId" to model.installationId,
            "modelId" to model.modelId,
            "version" to model.modelVersion,
            "source" to model.source.name,
            "selected" to (model.installationId == selected?.installationId),
            "state" to model.state.name,
            "compatible" to compatible(model),
            "inUse" to (count > 0),
            "leaseCount" to count,
            "pendingDelete" to (model.state == InstallationState.PENDING_DELETE),
        )
    }

    fun delete(installationId: String): Map<String, Any?> {
        repository.find(installationId)
            ?: throw ModelOperationException("MODEL_DELETE_FAILED", "模型安装不存在：$installationId")
        val wasSelected = repository.current()?.installationId == installationId
        repository.requestDelete(installationId)
        if (activeSessions() == 0) {
            if (runtime().loadedInstallationId == installationId) invalidateEngine("model.delete")
            repository.finalizePendingDeletes()
        }
        val leases = repository.leaseManager()
        val remaining = repository.find(installationId)
        val count = leases.refCount(installationId)
        return mapOf(
            "installationId" to installationId,
            "deleted" to (remaining == null),
            "pendingDelete" to (remaining?.state == InstallationState.PENDING_DELETE),
            "selected" to wasSelected,
            "inUse" to (count > 0),
            "leaseCount" to count,
        )
    }

    fun rollback(installationId: String?): InstalledModel {
        if (activeSessions() > 0) {
            throw ModelOperationException("MODEL_IN_USE", "模型正在录音或重识别，不能回滚")
        }
        val target = if (installationId != null) {
            val model = repository.find(installationId)
                ?: throw ModelOperationException("MODEL_ROLLBACK_FAILED", "模型安装不存在：$installationId")
            if (!compatible(model)) throw ModelOperationException("MODEL_ROLLBACK_FAILED", "只能回滚到兼容的 X-ASR 模型")
            if (model.state != InstallationState.ACTIVE) {
                throw ModelOperationException("MODEL_ROLLBACK_FAILED", "待删除的模型安装不能回滚：$installationId")
            }
            model
        } else {
            previousCompatibleInstallation()
                ?: throw ModelOperationException("MODEL_ROLLBACK_FAILED", "没有可回滚的兼容模型安装")
        }
        repository.select(target.installationId)
        invalidateEngine("model.rollback")
        warmup()
        return target
    }

    fun retryWarmup(): Map<String, Any?> {
        if (activeSessions() > 0) {
            throw ModelOperationException("MODEL_IN_USE", "模型正在录音或重识别，不能重建运行时")
        }
        invalidateEngine("model.retry")
        warmup()
        return readiness(repository.current())
    }

    private fun previousCompatibleInstallation(): InstalledModel? {
        val index = indexStore.load()
        val current = index.selectedInstallationId
        index.previousInstallationId
            ?.let { index.find(it) }
            ?.takeIf { compatible(it) && it.state == InstallationState.ACTIVE }
            ?.let { return it }
        return index.installations
            .filter { compatible(it) && it.state == InstallationState.ACTIVE && it.installationId != current }
            .maxByOrNull { it.installedAtUtcMs }
    }
}
