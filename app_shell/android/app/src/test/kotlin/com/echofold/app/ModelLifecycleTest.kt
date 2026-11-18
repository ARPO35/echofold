package com.echofold.app

import com.echofold.asr.model.ModelChannel
import com.echofold.asr.model.ModelManifest
import com.echofold.asr.model.ModelSource
import com.echofold.asr.repository.FileLeaseStore
import com.echofold.asr.repository.FileModelIndexStore
import com.echofold.asr.repository.InstalledModel
import com.echofold.asr.repository.InstallationState
import com.echofold.asr.repository.ModelLeaseManager
import com.echofold.asr.repository.ModelRepository
import com.echofold.asr.repository.ModelSnapshot
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File

/** 模型状态、删除、回滚与重试的契约：真实状态可查，租约与活动会话不被静默绕过。 */
class ModelLifecycleTest {
    @TempDir lateinit var root: File

    private class Fixture(root: File) {
        val indexStore = FileModelIndexStore(File(root, "index.json"))
        val leases = ModelLeaseManager(FileLeaseStore(File(root, "leases.json")))
        val repository = ModelRepository(indexStore, leases)
        val warm = ModelWarmupState()
        var activeSessions = 0
        var loadedInstallationId: String? = null
        var generation = 0
        var rebuildReason = "initial"
        val invalidations = mutableListOf<String>()
        var warmups = 0
        val lifecycle =
            ModelLifecycle(
                repository, indexStore, warm, MODEL_ID, MODEL_VERSION,
                { ModelLifecycle.RuntimeView(loadedInstallationId, generation, rebuildReason) },
                { activeSessions },
                { reason ->
                    invalidations += reason
                    // 生产实现 invalidateEngine 会关闭运行时并释放它的租约。
                    repository.releaseAllForOwner("local-speech-runtime")
                    loadedInstallationId = null
                },
                { warmups++ },
            )
    }

    private fun manifest(version: String = "1.0.0", modelId: String = MODEL_ID, shaSeed: Char = 'a'): ModelManifest =
        ModelManifest(
            modelId = modelId,
            version = version,
            signatureGeneration = 1,
            channel = ModelChannel.MANUAL,
            runtimeMinVersion = "1.13.6",
            abi = listOf("arm64-v8a"),
            url = "https://example.com/model.zip",
            sha256 = shaSeed.toString().repeat(64),
            compressedSize = 1024,
            extractedSize = 4096,
            license = "Apache-2.0",
            capabilities = listOf("segmented"),
        )

    private fun install(
        fixture: Fixture,
        installationId: String,
        manifest: ModelManifest,
        installedAtUtcMs: Long = 1_000L,
    ): InstalledModel {
        val directory = File(root, "installs/$installationId").apply { mkdirs() }
        val installed =
            ModelSnapshot(installationId, manifest, ModelSource.MANUAL, userConfirmed = true, installedAtUtcMs)
                .toInstalledModel(directory)
        fixture.repository.install(installed, select = true)
        return installed
    }

    @Test
    fun `ready 只在选中模型预热完成时为真`() {
        val fixture = Fixture(root)
        val model = install(fixture, "install-a", manifest())
        fixture.warm.markLoading(model.installationId)
        var readiness = fixture.lifecycle.readiness(fixture.repository.current())
        assertEquals(false, readiness["ready"])
        assertEquals(true, readiness["preparing"])
        assertNull(readiness["failure"])

        fixture.warm.markFailed(model.installationId, "native init boom")
        readiness = fixture.lifecycle.readiness(fixture.repository.current())
        assertEquals(false, readiness["ready"])
        assertEquals(false, readiness["preparing"])
        assertEquals(
            mapOf("installationId" to model.installationId, "message" to "native init boom"),
            readiness["failure"],
        )

        fixture.warm.markReady("other-install")
        assertEquals(false, fixture.lifecycle.readiness(fixture.repository.current())["ready"])

        fixture.warm.markReady(model.installationId)
        readiness = fixture.lifecycle.readiness(fixture.repository.current())
        assertEquals(true, readiness["ready"])
        assertNull(readiness["failure"])
        assertEquals(0, readiness["runtimeGeneration"])
    }

    @Test
    fun `不兼容安装即使预热成功也不就绪`() {
        val fixture = Fixture(root)
        install(fixture, "install-old", manifest(version = "0.9.0", modelId = "x-asr"))
        val selected = fixture.repository.current()
        fixture.warm.markReady("install-old")
        val readiness = fixture.lifecycle.readiness(selected)
        assertEquals(false, readiness["ready"])
        assertEquals(false, fixture.lifecycle.modelEntry(selected!!, selected)["compatible"])
    }

    @Test
    fun `modelEntry 暴露租用与 pending-delete`() {
        val fixture = Fixture(root)
        val model = install(fixture, "install-a", manifest())
        val lease = fixture.repository.acquireLease(model.installationId, "session-1")
        val entry = fixture.lifecycle.modelEntry(fixture.repository.find(model.installationId)!!, model)
        assertEquals(true, entry["inUse"])
        assertEquals(1, entry["leaseCount"])
        assertEquals(false, entry["pendingDelete"])
        assertEquals(true, entry["selected"])

        fixture.repository.requestDelete(model.installationId)
        val pending = fixture.lifecycle.modelEntry(fixture.repository.find(model.installationId)!!, model)
        assertEquals(true, pending["pendingDelete"])
        assertEquals(InstallationState.PENDING_DELETE.name, pending["state"])

        fixture.repository.releaseLease(lease.leaseId)
    }

    @Test
    fun `删除选中且无租用的模型会物理清理并切换选择`() {
        val fixture = Fixture(root)
        val first = install(fixture, "install-a", manifest())
        val second = install(fixture, "install-b", manifest())
        val result = fixture.lifecycle.delete(second.installationId)
        assertEquals(true, result["deleted"])
        assertEquals(false, result["pendingDelete"])
        assertNull(fixture.repository.find(second.installationId))
        assertEquals(first.installationId, fixture.repository.current()?.installationId)
        assertFalse(File(second.directoryPath).exists())
    }

    @Test
    fun `仍被会话租用的模型只标 pending-delete，释放后才物理清理`() {
        val fixture = Fixture(root)
        val model = install(fixture, "install-a", manifest())
        val lease = fixture.repository.acquireLease(model.installationId, "session-1")
        val result = fixture.lifecycle.delete(model.installationId)
        assertEquals(false, result["deleted"])
        assertEquals(true, result["pendingDelete"])
        assertEquals(true, result["inUse"])
        assertEquals(1, result["leaseCount"])
        assertTrue(File(model.directoryPath).exists())
        assertEquals(
            InstallationState.PENDING_DELETE,
            fixture.repository.find(model.installationId)?.state,
        )

        fixture.repository.releaseLease(lease.leaseId)
        assertNull(fixture.repository.find(model.installationId))
        assertFalse(File(model.directoryPath).exists())
    }

    @Test
    fun `删除已加载运行时释放租约后清理并重建运行时标记`() {
        val fixture = Fixture(root)
        val model = install(fixture, "install-a", manifest())
        fixture.loadedInstallationId = model.installationId
        fixture.repository.acquireLease(model.installationId, "local-speech-runtime")
        val result = fixture.lifecycle.delete(model.installationId)
        assertEquals(true, result["deleted"])
        assertEquals(listOf("model.delete"), fixture.invalidations)
        assertNull(fixture.repository.find(model.installationId))
    }

    @Test
    fun `活动会话期间回滚被拒绝且选择不变`() {
        val fixture = Fixture(root)
        val first = install(fixture, "install-a", manifest())
        val second = install(fixture, "install-b", manifest())
        fixture.activeSessions = 1
        val failure = assertThrows(ModelOperationException::class.java) { fixture.lifecycle.rollback(null) }
        assertEquals("MODEL_IN_USE", failure.code)
        assertEquals(second.installationId, fixture.repository.current()?.installationId)
        assertEquals(0, fixture.warmups)
        assertTrue(fixture.invalidations.isEmpty())
        assertNotNull(first)
    }

    @Test
    fun `回滚跳过不兼容安装并只选兼容版本`() {
        val fixture = Fixture(root)
        val old = install(fixture, "install-old", manifest(version = "0.9.0", modelId = "x-asr"), installedAtUtcMs = 500L)
        val compatibleA = install(fixture, "install-a", manifest())
        val compatibleB = install(fixture, "install-b", manifest())

        val target = fixture.lifecycle.rollback(null)
        assertEquals(compatibleA.installationId, target.installationId)
        assertEquals(compatibleA.installationId, fixture.repository.current()?.installationId)
        assertEquals(listOf("model.rollback"), fixture.invalidations)
        assertEquals(1, fixture.warmups)

        val rejected = assertThrows(ModelOperationException::class.java) {
            fixture.lifecycle.rollback(old.installationId)
        }
        assertEquals("MODEL_ROLLBACK_FAILED", rejected.code)
        assertEquals(compatibleA.installationId, fixture.repository.current()?.installationId)
        assertEquals(compatibleA.installationId, target.installationId)
        assertEquals(compatibleB.installationId, fixture.repository.find(compatibleB.installationId)?.installationId)
    }

    @Test
    fun `没有兼容回滚目标时明确失败`() {
        val fixture = Fixture(root)
        install(fixture, "install-old", manifest(version = "0.9.0", modelId = "x-asr"))
        install(fixture, "install-a", manifest())
        val failure = assertThrows(ModelOperationException::class.java) { fixture.lifecycle.rollback(null) }
        assertEquals("MODEL_ROLLBACK_FAILED", failure.code)
    }

    @Test
    fun `重试重建运行时并重新预热，活动会话期间拒绝`() {
        val fixture = Fixture(root)
        install(fixture, "install-a", manifest())
        fixture.activeSessions = 1
        val blocked = assertThrows(ModelOperationException::class.java) { fixture.lifecycle.retryWarmup() }
        assertEquals("MODEL_IN_USE", blocked.code)
        assertEquals(0, fixture.warmups)

        fixture.activeSessions = 0
        fixture.lifecycle.retryWarmup()
        assertEquals(listOf("model.retry"), fixture.invalidations)
        assertEquals(1, fixture.warmups)
    }

    private companion object {
        const val MODEL_ID = "sensevoice-int8-silero-eres2net"
        const val MODEL_VERSION = "1.0.0"
    }
}