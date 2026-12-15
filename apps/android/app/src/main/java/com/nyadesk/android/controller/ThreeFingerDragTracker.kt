package com.nyadesk.android.controller

import kotlin.math.hypot

/**
 * Pure-Kotlin state for the three-finger middle-button gesture.
 *
 * The drag threshold is measured against the centroid of the gesture anchor (the moment the
 * third finger landed), never against the previous frame: a slow drag moves only a few pixels
 * per event, so a per-frame comparison would never cross the touch slop and the gesture would
 * end up as a middle click. The first [DragStep] after crossing the slop carries the travel
 * accumulated since the anchor; later steps carry per-sample deltas.
 *
 * Gesture ownership follows the pointers: when a pointer lifts and fewer than three remain, a
 * pending gesture ends (the caller decides the tap from the state before this call) and a
 * dragging gesture must release the middle button. While three or more pointers remain, the
 * centroid is re-anchored to the remaining pointers so a fourth finger joining or leaving does
 * not produce a jump and does not restart or duplicate the drag.
 */
class ThreeFingerDragTracker(private val slopPx: Float) {

    enum class Phase { IDLE, PENDING, DRAGGING }

    /** One movement to apply to the virtual cursor; [startedDrag] marks the PENDING -> DRAGGING step. */
    data class DragStep(val dxPx: Float, val dyPx: Float, val dtMs: Long, val startedDrag: Boolean)

    var phase: Phase = Phase.IDLE
        private set

    val isActive: Boolean get() = phase != Phase.IDLE
    val isPending: Boolean get() = phase == Phase.PENDING
    val isDragging: Boolean get() = phase == Phase.DRAGGING

    /** Centroid travel from the current anchor, in pixels. */
    var driftPx: Float = 0f
        private set

    private var anchorX = 0f
    private var anchorY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var lastSampleMs = 0L

    /**
     * A pointer went down while [count] >= 3 pointers are on screen. Starting from IDLE this
     * begins a fresh pending gesture; while PENDING or DRAGGING an extra finger only re-bases
     * the centroid, so the drag keeps ownership of the middle button.
     */
    fun onPointersDown(count: Int, centroidX: Float, centroidY: Float, nowMs: Long) {
        if (count < 3) return
        when (phase) {
            Phase.IDLE -> {
                phase = Phase.PENDING
                reanchor(centroidX, centroidY, nowMs)
            }
            Phase.PENDING, Phase.DRAGGING -> reanchor(centroidX, centroidY, nowMs)
        }
    }

    /** Re-base the centroid after a pointer joined or left while at least three remain. */
    fun reanchor(centroidX: Float, centroidY: Float, nowMs: Long) {
        if (phase == Phase.IDLE) return
        anchorX = centroidX
        anchorY = centroidY
        lastX = centroidX
        lastY = centroidY
        lastSampleMs = nowMs
        driftPx = 0f
    }

    /**
     * A move sample with [count] >= 3 pointers at centroid ([centroidX], [centroidY]).
     * Returns null while still PENDING below the slop; otherwise the step to apply.
     */
    fun onPointersMove(count: Int, centroidX: Float, centroidY: Float, nowMs: Long): DragStep? {
        if (count < 3 || phase == Phase.IDLE) return null
        val dtMs = (nowMs - lastSampleMs).coerceAtLeast(0L)
        lastSampleMs = nowMs
        return when (phase) {
            Phase.PENDING -> {
                driftPx = hypot((centroidX - anchorX).toDouble(), (centroidY - anchorY).toDouble()).toFloat()
                if (driftPx <= slopPx) {
                    lastX = centroidX
                    lastY = centroidY
                    null
                } else {
                    val dx = centroidX - anchorX
                    val dy = centroidY - anchorY
                    lastX = centroidX
                    lastY = centroidY
                    phase = Phase.DRAGGING
                    DragStep(dx, dy, dtMs, startedDrag = true)
                }
            }
            Phase.DRAGGING -> {
                val dx = centroidX - lastX
                val dy = centroidY - lastY
                lastX = centroidX
                lastY = centroidY
                DragStep(dx, dy, dtMs, startedDrag = false)
            }
            Phase.IDLE -> null
        }
    }

    /**
     * A pointer lifted, leaving [remainingPointers] pointers on screen.
     * Returns true when an active middle-button drag ended and the button must be released.
     * Fewer than three remaining always ends the tracked gesture (callers read [isPending] /
     * [isDragging] before calling to decide whether a tap or a button release is due).
     */
    fun onPointerUp(remainingPointers: Int): Boolean {
        if (phase == Phase.IDLE || remainingPointers >= 3) return false
        val wasDragging = phase == Phase.DRAGGING
        reset()
        return wasDragging
    }

    fun reset() {
        phase = Phase.IDLE
        anchorX = 0f
        anchorY = 0f
        lastX = 0f
        lastY = 0f
        lastSampleMs = 0L
        driftPx = 0f
    }
}
