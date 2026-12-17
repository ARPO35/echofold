package com.echofold.app.playback

/**
 * 真实端点策略：可继续预取的边缘靠节流等待，只有真实缺口/文件终点才允许静音。
 * 拖动时到端点保持可反向恢复；稳态到真实终点必须结束播放。
 */
internal object ScratchBoundaryPolicy {
    fun shouldTerminate(
        step: Double,
        canForward: Boolean,
        canBackward: Boolean,
        atBoundary: Boolean,
        dragging: Boolean,
    ): Boolean =
        (!dragging && !canForward && atBoundary && step > 0.0) ||
            (!dragging && !canBackward && atBoundary && step < 0.0)
}
