package com.echofold.asr.install

import com.echofold.asr.internal.copyToFileAndSync
import java.io.BufferedInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.zip.ZipInputStream

/** 安装/下载失败；消息面向用户与日志，必须包含失败阶段与可操作信息。 */
class ModelInstallException(message: String, cause: Throwable? = null) : Exception(message, cause)

/**
 * 模型工件解包（ZIP 容器）。拒绝绝对路径、`..` 越界与重复条目，
 * 解包在独立临时目录完成，返回解压后文件字节总数供清单校验。
 */
internal object ZipModelArchive {
    fun extract(archive: File, destination: File): Long {
        require(destination.isDirectory) { "解压目标目录不存在：$destination" }
        val destinationRoot = destination.canonicalFile
        var total = 0L
        try {
            ZipInputStream(BufferedInputStream(FileInputStream(archive))).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    val name = entry.name
                    if (name.isBlank()) throw ModelInstallException("ZIP 条目名称为空")
                    val target = File(destinationRoot, name).canonicalFile
                    if (!isInside(destinationRoot, target)) {
                        throw ModelInstallException("ZIP 条目越界：$name")
                    }
                    if (entry.isDirectory) {
                        ensureDirectory(target, name)
                    } else {
                        val parent = target.parentFile
                        if (parent != null) ensureDirectory(parent, parent.absolutePath)
                        if (target.exists()) throw ModelInstallException("ZIP 条目重复：$name")
                        FileOutputStream(target).use { output ->
                            total += copyToFileAndSync(zip, output)
                        }
                    }
                    zip.closeEntry()
                }
            }
        } catch (e: ModelInstallException) {
            throw e
        } catch (e: Exception) {
            throw ModelInstallException("解包模型工件失败：${archive.name}", e)
        }
        return total
    }

    private fun ensureDirectory(directory: File, label: String) {
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            throw ModelInstallException("无法创建 ZIP 目录：$label")
        }
    }

    private fun isInside(root: File, target: File): Boolean {
        val rootPath = root.path
        return target.path == rootPath || target.path.startsWith(rootPath + File.separator)
    }
}
