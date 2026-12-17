package com.echofold.app.playback

import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** 真实端点终止策略：拖动可反向恢复，稳态到 EOF 结束并上报失效。 */
class ScratchBoundaryPolicyTest {

    @Test
    fun `稳态正向到真实终点终止`() {
        assertTrue(
            ScratchBoundaryPolicy.shouldTerminate(
                step = 1.0,
                canForward = false,
                canBackward = true,
                atBoundary = true,
                dragging = false,
            ),
        )
    }

    @Test
    fun `拖动到真实终点保持运行以便反向恢复`() {
        assertFalse(
            ScratchBoundaryPolicy.shouldTerminate(
                step = 2.0,
                canForward = false,
                canBackward = true,
                atBoundary = true,
                dragging = true,
            ),
        )
    }

    @Test
    fun `仍可预取的边缘不终止`() {
        assertFalse(
            ScratchBoundaryPolicy.shouldTerminate(
                step = 2.0,
                canForward = true,
                canBackward = true,
                atBoundary = true,
                dragging = false,
            ),
        )
    }

    @Test
    fun `稳态反向到真实起点终止`() {
        assertTrue(
            ScratchBoundaryPolicy.shouldTerminate(
                step = -1.0,
                canForward = true,
                canBackward = false,
                atBoundary = true,
                dragging = false,
            ),
        )
    }

    @Test
    fun `零速率在端点不终止`() {
        assertFalse(
            ScratchBoundaryPolicy.shouldTerminate(
                step = 0.0,
                canForward = false,
                canBackward = false,
                atBoundary = true,
                dragging = false,
            ),
        )
    }
}
