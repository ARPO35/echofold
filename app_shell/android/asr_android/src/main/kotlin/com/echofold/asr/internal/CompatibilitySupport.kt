package com.echofold.asr.internal

import com.echofold.asr.model.VersionNumber

/** 设备 ABI 是否被清单支持（单设备主 ABI，安装路径使用）。 */
internal fun List<String>.supportsDeviceAbi(deviceAbi: String): Boolean = contains(deviceAbi)

/** 设备任一支持的 ABI 是否与清单交集（多 ABI 设备，引擎创建路径使用）。 */
internal fun List<String>.supportsAnyDeviceAbi(deviceAbis: List<String>): Boolean = deviceAbis.any { it in this }

/** 运行时版本兼容检查；非法版本号与低于下限分别交给调用方抛各自契约的异常。 */
internal inline fun requireRuntimeCompatible(
    runtimeVersion: String,
    runtimeMinVersion: String,
    onInvalid: (IllegalArgumentException) -> Nothing,
    onTooLow: () -> Nothing,
) {
    val compatible = try {
        VersionNumber.atLeast(runtimeVersion, runtimeMinVersion)
    } catch (e: IllegalArgumentException) {
        onInvalid(e)
    }
    if (!compatible) onTooLow()
}
