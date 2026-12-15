package com.nyadesk.android.controller

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.TouchInputMode
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.pow

data class VirtualCursorState(
    val x: Double = 0.5,
    val y: Double = 0.5,
    val visible: Boolean = false,
)

/**
 * Pure-Kotlin math helpers for touchpad pointer acceleration and hardware mouse
 * button-state diffing (JVM unit-testable without Android dependencies).
 */
object TouchpadPointerMath {

    /**
     * Converts relative finger/mouse movement `(dxPx, dyPx)` into normalized remote cursor delta
     * with smooth non-linear pointer acceleration: slow motions give sub-pixel precision while
     * brisk swipes cross the screen effortlessly.
     */
    fun applyRelativeDelta(
        currentX: Double,
        currentY: Double,
        dxPx: Float,
        dyPx: Float,
        referenceWidthPx: Float,
        referenceHeightPx: Float,
        dtMs: Long = 2L,
        sensitivity: Float = 1.25f,
    ): NormalizedPoint {
        val refW = referenceWidthPx.coerceAtLeast(1f)
        val refH = referenceHeightPx.coerceAtLeast(1f)
        val dist = hypot(dxPx.toDouble(), dyPx.toDouble())
        if (dist <= 0.0) return NormalizedPoint(currentX, currentY)

        // Speed in pixels/ms; smooth acceleration curve between 0.75x (micro) and 2.6x (fast flick).
        val clampedDt = dtMs.coerceIn(2L, 64L).toDouble()
        val speedPxPerMs = dist / clampedDt
        val accel = (0.75 + speedPxPerMs.pow(1.15) * 0.95).coerceIn(0.75, 2.6)

        val nx = (currentX + (dxPx * accel * sensitivity) / refW).coerceIn(0.0, 1.0)
        val ny = (currentY + (dyPx * accel * sensitivity) / refH).coerceIn(0.0, 1.0)
        return NormalizedPoint(nx, ny)
    }

    /**
     * Converts Android [MotionEvent] buttonState bitmask into a set of NyaDesk protocol mouse button IDs:
     * 1=Left, 2=Right, 3=Middle, 4=Back, 5=Forward.
     */
    fun extractPressedButtons(buttonState: Int): Set<Int> {
        val result = LinkedHashSet<Int>(4)
        if ((buttonState and BUTTON_MASK_PRIMARY) != 0) result.add(InputEvent.BUTTON_LEFT)
        if ((buttonState and BUTTON_MASK_SECONDARY) != 0) result.add(InputEvent.BUTTON_RIGHT)
        if ((buttonState and BUTTON_MASK_TERTIARY) != 0) result.add(InputEvent.BUTTON_MIDDLE)
        if ((buttonState and BUTTON_MASK_BACK) != 0) result.add(InputEvent.BUTTON_BACK)
        if ((buttonState and BUTTON_MASK_FORWARD) != 0) result.add(InputEvent.BUTTON_FORWARD)
        return result
    }

    // Mirror Android MotionEvent.BUTTON_* constants so JVM tests do not depend on android.jar stubs.
    const val BUTTON_MASK_PRIMARY = 1 shl 0   // MotionEvent.BUTTON_PRIMARY (1)
    const val BUTTON_MASK_SECONDARY = 1 shl 1 // MotionEvent.BUTTON_SECONDARY (2)
    const val BUTTON_MASK_TERTIARY = 1 shl 2  // MotionEvent.BUTTON_TERTIARY (4)
    const val BUTTON_MASK_BACK = 1 shl 3      // MotionEvent.BUTTON_BACK (8)
    const val BUTTON_MASK_FORWARD = 1 shl 4   // MotionEvent.BUTTON_FORWARD (16)
}

/**
 * Unified input controller handling:
 * - **Direct Touch mode**: tap=left click (rapid repeat=double click), long-press=right click,
 *   1-finger drag=left-button drag, 2-finger parallel drag=axis-locked scroll wheel,
 *   2-finger tap=right click, 2-finger pinch=zoom/pan, 3-finger drag=middle-button drag.
 * - **Touchpad mode**: virtual local cursor, relative accelerated movement, tap=left click,
 *   2-finger tap=right click, 3-finger tap=middle click, tap-and-drag=left-button drag,
 *   2-finger scroll=axis-locked wheel, 2-finger pinch=zoom/pan.
 * - **External hardware mouse**: hover move, buttons 1..5 and scroll wheel while the pointer is
 *   over the remote surface (pointer capture is intentionally not implemented).
 */
class TouchInputController(
    context: Context,
    private val coordinateMapper: CoordinateMapper,
    private val onInputEvent: (InputEvent) -> Unit,
    private val onTransformChanged: () -> Unit,
    private val onCursorChanged: (VirtualCursorState) -> Unit,
    private val screenProvider: () -> Int = { 0 },
) {
    private val handler = Handler(Looper.getMainLooper())
    private val density = context.resources.displayMetrics.density.coerceAtLeast(1f)
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop.toFloat().coerceAtLeast(12f)
    private val longPressTimeoutMs = ViewConfiguration.getLongPressTimeout().toLong().coerceIn(350L, 650L)
    private val doubleTapTimeoutMs = ViewConfiguration.getDoubleTapTimeout().toLong().coerceIn(220L, 400L)
    private val tapTimeoutMs = 240L

    var touchMode: TouchInputMode = TouchInputMode.DIRECT_TOUCH
        set(value) {
            if (field == value) return
            resetState()
            field = value
            notifyCursorChanged()
        }

    var controlEnabled: Boolean = true
        set(value) {
            if (field == value) return
            field = value
            if (!value) resetState()
            notifyCursorChanged()
        }

    /** Keeps the virtual pointer drawn outside touchpad mode (used by the mouse bar). */
    var cursorRequested: Boolean = false
        set(value) {
            if (field == value) return
            field = value
            notifyCursorChanged()
        }

    private var cursorX: Double = 0.5
    private var cursorY: Double = 0.5

    // 500 Hz (2 ms) mouse move coalescing.
    private var lastMoveSentMs: Long = 0L
    private var pendingMove: InputEvent.MouseMove? = null
    private var moveFlushScheduled = false
    private val flushMoveRunnable = Runnable {
        moveFlushScheduled = false
        flushPendingMove(forceDrop = false)
    }

    // Hardware mouse button tracking
    private var lastMouseButtons: Set<Int> = emptySet()

    // Multi-touch / gesture state
    private enum class GestureMode {
        NONE,
        SINGLE_PENDING,
        DIRECT_DRAG,
        TOUCHPAD_MOVE,
        TOUCHPAD_DRAG,
        TWO_FINGER_PENDING,
        TWO_FINGER_SCROLL,
        TWO_FINGER_ZOOM_PAN,
        THREE_FINGER_PENDING,
        THREE_FINGER_DRAG,
    }

    private var gestureMode = GestureMode.NONE
    private var downTimeMs = 0L
    private var downX = 0f
    private var downY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var lastMoveTimeMs = 0L
    private var maxPointerCount = 0

    // Double-tap / tap-and-drag state
    private var lastTapUpTimeMs = 0L
    private var lastTapX = 0f
    private var lastTapY = 0f
    private var pendingTouchpadTapDrag = false

    // Two-finger tracking
    private var initialSpan = 0f
    private var lastSpan = 0f
    private var lastFocusX = 0f
    private var lastFocusY = 0f
    private var twoFingerStart: NormalizedPoint? = null
    private var twoFingerMovedDistance = 0f
    // Three-finger middle-button gesture: anchored centroid tracking and pointer ownership.
    private val threeFinger = ThreeFingerDragTracker(touchSlop)

    private val scrollAxis = TouchGestureMath.ScrollAxisAccumulator(
        pixelsPerStep = 10f * density,
        axisLockPx = 6f * density,
    )
    private val singleTapSequence = TouchGestureMath.TapSequence(
        timeoutMs = doubleTapTimeoutMs,
        slopPx = touchSlop * 4f,
    )
    private val twoFingerTapSequence = TouchGestureMath.TapSequence(
        timeoutMs = doubleTapTimeoutMs,
        slopPx = touchSlop * 4f,
    )
    private var hostViewForHaptic: View? = null

    private val longPressRunnable = Runnable {
        if (!controlEnabled || touchMode != TouchInputMode.DIRECT_TOUCH) return@Runnable
        if (gestureMode == GestureMode.SINGLE_PENDING && maxPointerCount == 1) {
            val norm = coordinateMapper.viewToNormalized(downX, downY, clampOutside = false) ?: return@Runnable
            hostViewForHaptic?.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            singleTapSequence.reset()
            emitClickAt(norm.x, norm.y, InputEvent.BUTTON_RIGHT)
            gestureMode = GestureMode.NONE
        }
    }

    fun currentCursorState(): VirtualCursorState = VirtualCursorState(
        x = cursorX,
        y = cursorY,
        visible = controlEnabled && (touchMode == TouchInputMode.TOUCHPAD || cursorRequested),
    )

    fun resetState() {
        flushPendingMove(forceDrop = true)
        cancelActiveTouchGestures()
        if (controlEnabled) lastMouseButtons.forEach { emitMouseButton(it, down = false) }
        lastMouseButtons = emptySet()
        lastTapUpTimeMs = 0L
    }

    fun clickMouse(button: Int): Boolean {
        if (!canUseToolbarPointer()) return false
        emitClickAt(cursorX, cursorY, button)
        return true
    }

    fun scrollMouse(direction: Int): Boolean {
        if (!canUseToolbarPointer()) return false
        sendMouseMoveImmediate(cursorX, cursorY)
        onInputEvent(InputEvent.Wheel(dx = 0.0, dy = direction.toDouble()))
        return true
    }

    /** Relative pointer movement fed by the floating mouse bar's slide pad. */
    fun moveCursorRelative(dxPx: Float, dyPx: Float, dtMs: Long) {
        if (!controlEnabled) return
        moveVirtualCursor(dxPx, dyPx, dtMs)
    }

    /** Wheel steps fed by the floating mouse bar; positive scrolls up. */
    fun scrollWheel(steps: Int) {
        if (!controlEnabled || steps == 0) return
        flushPendingMove(forceDrop = false)
        onInputEvent(InputEvent.Wheel(dx = 0.0, dy = steps.toDouble()))
    }

    private fun canUseToolbarPointer(): Boolean =
        controlEnabled && gestureMode == GestureMode.NONE && lastMouseButtons.isEmpty()

    fun onTouchEvent(view: View, event: MotionEvent): Boolean {
        hostViewForHaptic = view
        if (isHardwareMouseEvent(event)) {
            return handleHardwareMouseEvent(event)
        }

        val now = event.eventTime
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                handler.removeCallbacks(longPressRunnable)
                scrollAxis.reset()
                downTimeMs = now
                downX = event.x
                downY = event.y
                lastX = event.x
                lastY = event.y
                lastMoveTimeMs = now
                maxPointerCount = 1

                if (touchMode == TouchInputMode.TOUCHPAD) {
                    val withinDoubleTap = lastTapUpTimeMs != 0L && (now - lastTapUpTimeMs) <= doubleTapTimeoutMs &&
                        hypot((event.x - lastTapX).toDouble(), (event.y - lastTapY).toDouble()) <= touchSlop * 4f
                    pendingTouchpadTapDrag = withinDoubleTap
                    gestureMode = GestureMode.SINGLE_PENDING
                } else {
                    pendingTouchpadTapDrag = false
                    val inVideo = coordinateMapper.viewToNormalized(downX, downY, clampOutside = false) != null
                    gestureMode = if (inVideo) GestureMode.SINGLE_PENDING else GestureMode.NONE
                    if (controlEnabled && inVideo) {
                        handler.postDelayed(longPressRunnable, longPressTimeoutMs)
                    }
                }
                return true
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                handler.removeCallbacks(longPressRunnable)
                val count = event.pointerCount
                if (count > maxPointerCount) maxPointerCount = count

                // Release any active single-finger drag before transitioning to multi-touch.
                if (gestureMode == GestureMode.DIRECT_DRAG || gestureMode == GestureMode.TOUCHPAD_DRAG) {
                    flushPendingMove(forceDrop = false)
                    emitMouseButton(InputEvent.BUTTON_LEFT, down = false)
                }

                if (count == 2) {
                    val span = pointerSpan(event)
                    initialSpan = span
                    lastSpan = span
                    lastFocusX = (event.getX(0) + event.getX(1)) * 0.5f
                    lastFocusY = (event.getY(0) + event.getY(1)) * 0.5f
                    twoFingerStart = coordinateMapper.viewToNormalized(lastFocusX, lastFocusY, clampOutside = false)
                    twoFingerMovedDistance = 0f
                    scrollAxis.reset()
                    gestureMode = GestureMode.TWO_FINGER_PENDING
                } else if (count >= 3) {
                    val focus = pointerCentroid(event)
                    val continuingThreeFinger = threeFinger.isActive
                    threeFinger.onPointersDown(count, focus.first, focus.second, now)
                    lastFocusX = focus.first
                    lastFocusY = focus.second
                    lastMoveTimeMs = now
                    if (!continuingThreeFinger) {
                        singleTapSequence.reset()
                        twoFingerTapSequence.reset()
                        gestureMode = GestureMode.THREE_FINGER_PENDING
                    } else if (threeFinger.isDragging) {
                        // A further finger joined an in-progress drag: keep the middle button held.
                        gestureMode = GestureMode.THREE_FINGER_DRAG
                    }
                }
                return true
            }

            MotionEvent.ACTION_MOVE -> {
                handleTouchMove(event, now)
                return true
            }

            MotionEvent.ACTION_POINTER_UP -> {
                handler.removeCallbacks(longPressRunnable)
                val remaining = event.pointerCount - 1
                if (remaining == 1 && gestureMode == GestureMode.TWO_FINGER_ZOOM_PAN) {
                    // Stay neutral until all fingers lift so we don't accidentally click/drag after zoom.
                    gestureMode = GestureMode.NONE
                }
                if (remaining < 3) {
                    when (gestureMode) {
                        GestureMode.THREE_FINGER_PENDING -> {
                            // The grip broke before a drag started. Resolve the pending gesture here
                            // instead of letting its state linger until the final finger lifts: moves
                            // of the remaining fingers must not be swallowed by a stale three-finger
                            // mode, and a later ACTION_UP must not turn into a middle click.
                            val elapsed = now - downTimeMs
                            if (controlEnabled && threeFinger.isPending && elapsed <= tapTimeoutMs + 80L) {
                                emitClickAt(cursorX, cursorY, InputEvent.BUTTON_MIDDLE)
                            }
                            gestureMode = GestureMode.NONE
                            threeFinger.reset()
                        }
                        GestureMode.THREE_FINGER_DRAG -> {
                            // End the middle-button drag as soon as the three-finger grip breaks.
                            if (controlEnabled) {
                                flushPendingMove(forceDrop = false)
                                emitMouseButton(InputEvent.BUTTON_MIDDLE, down = false)
                            }
                            gestureMode = GestureMode.NONE
                            threeFinger.reset()
                        }
                        else -> threeFinger.reset()
                    }
                } else if (threeFinger.isActive) {
                    // Still three or more pointers: re-base the centroid of the remaining pointers
                    // so the lifted finger does not look like a drag on the next move sample.
                    val centroid = pointerCentroidExcluding(event, event.actionIndex)
                    threeFinger.reanchor(centroid.first, centroid.second, now)
                    lastMoveTimeMs = now
                }
                return true
            }

            MotionEvent.ACTION_UP -> {
                handler.removeCallbacks(longPressRunnable)
                handleTouchUp(event, now)
                return true
            }

            MotionEvent.ACTION_CANCEL -> {
                resetState()
                return true
            }
        }
        return false
    }

    fun onHoverEvent(event: MotionEvent): Boolean {
        if (!controlEnabled) return false
        if (event.actionMasked == MotionEvent.ACTION_HOVER_MOVE ||
            event.actionMasked == MotionEvent.ACTION_HOVER_ENTER
        ) {
            val norm = coordinateMapper.viewToNormalized(event.x, event.y, clampOutside = false) ?: return false
            cursorX = norm.x
            cursorY = norm.y
            notifyCursorChanged()
            enqueueMouseMove(norm.x, norm.y)
            return true
        }
        return false
    }

    fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (!controlEnabled) return false
        if ((event.source and InputDevice.SOURCE_CLASS_POINTER) == 0) return false

        when (event.actionMasked) {
            MotionEvent.ACTION_SCROLL -> {
                val hScroll = event.getAxisValue(MotionEvent.AXIS_HSCROLL).toDouble()
                val vScroll = event.getAxisValue(MotionEvent.AXIS_VSCROLL).toDouble()
                if (hScroll != 0.0 || vScroll != 0.0) {
                    val target = coordinateMapper.viewToNormalized(event.x, event.y, clampOutside = false)
                        ?: return false
                    moveCursorImmediately(target.x, target.y)
                    onInputEvent(InputEvent.Wheel(dx = hScroll, dy = vScroll))
                }
                return true
            }

            MotionEvent.ACTION_HOVER_MOVE -> return onHoverEvent(event)

            MotionEvent.ACTION_BUTTON_PRESS, MotionEvent.ACTION_BUTTON_RELEASE -> {
                return handleHardwareMouseEvent(event)
            }
        }
        return false
    }

    private fun handleTouchMove(event: MotionEvent, now: Long) {
        if (event.pointerCount >= 3 &&
            (gestureMode == GestureMode.THREE_FINGER_PENDING || gestureMode == GestureMode.THREE_FINGER_DRAG)
        ) {
            val (focusX, focusY) = pointerCentroid(event)
            // The slop is measured from the gesture anchor, not from the previous sample: a slow
            // three-finger drag moves a few pixels per frame and must still become a middle-button
            // drag instead of ending as a middle click.
            val step = threeFinger.onPointersMove(event.pointerCount, focusX, focusY, now)
            if (step != null) {
                if (step.startedDrag) {
                    gestureMode = GestureMode.THREE_FINGER_DRAG
                    if (controlEnabled) {
                        flushPendingMove(forceDrop = false)
                        sendMouseMoveImmediate(cursorX, cursorY)
                        emitMouseButton(InputEvent.BUTTON_MIDDLE, down = true)
                    }
                }
                if (gestureMode == GestureMode.THREE_FINGER_DRAG) {
                    // The first step covers the travel from the anchor, so the slow pre-threshold
                    // movement is not lost.
                    moveVirtualCursor(step.dxPx, step.dyPx, step.dtMs)
                }
            }
            lastFocusX = focusX
            lastFocusY = focusY
            lastMoveTimeMs = now
            return
        }

        if (event.pointerCount >= 2 &&
            (gestureMode == GestureMode.TWO_FINGER_PENDING ||
                gestureMode == GestureMode.TWO_FINGER_SCROLL ||
                gestureMode == GestureMode.TWO_FINGER_ZOOM_PAN)
        ) {
            val focusX = (event.getX(0) + event.getX(1)) * 0.5f
            val focusY = (event.getY(0) + event.getY(1)) * 0.5f
            val span = pointerSpan(event)
            val dx = focusX - lastFocusX
            val dy = focusY - lastFocusY
            val spanDelta = abs(span - initialSpan)
            twoFingerMovedDistance += hypot(dx.toDouble(), dy.toDouble()).toFloat()

            if (gestureMode == GestureMode.TWO_FINGER_PENDING) {
                val pinchThreshold = touchSlop * 1.8f
                val scrollThreshold = touchSlop * 1.1f
                if (spanDelta > pinchThreshold || (coordinateMapper.scale > 1.02f && twoFingerMovedDistance > scrollThreshold)) {
                    // Pinch-to-zoom or pan while zoomed in
                    gestureMode = GestureMode.TWO_FINGER_ZOOM_PAN
                } else if (twoFingerMovedDistance > scrollThreshold) {
                    gestureMode = GestureMode.TWO_FINGER_SCROLL
                }
                if (gestureMode != GestureMode.TWO_FINGER_PENDING) {
                    // A committed scroll/zoom is not a tap sequence.
                    twoFingerTapSequence.reset()
                }
            }

            when (gestureMode) {
                GestureMode.TWO_FINGER_ZOOM_PAN -> {
                    val scaleFactor = if (lastSpan > 1f) span / lastSpan else 1f
                    if (abs(scaleFactor - 1f) > 0.002f) {
                        coordinateMapper.zoomAtFocus(scaleFactor, lastFocusX, lastFocusY)
                    }
                    coordinateMapper.panBy(dx, dy)
                    onTransformChanged()
                }

                GestureMode.TWO_FINGER_SCROLL -> {
                    val anchor = twoFingerStart
                    if (controlEnabled && (touchMode == TouchInputMode.TOUCHPAD || anchor != null)) {
                        val delta = scrollAxis.accumulate(dx, dy)
                        if (delta.hasSteps) {
                            if (touchMode == TouchInputMode.DIRECT_TOUCH && anchor != null) {
                                moveCursorImmediately(anchor.x, anchor.y)
                            } else {
                                flushPendingMove(forceDrop = false)
                            }
                            // Natural two-finger scroll: dragging down scrolls up (+dy), dragging up scrolls down (-dy)
                            onInputEvent(
                                InputEvent.Wheel(dx = delta.stepsX.toDouble(), dy = delta.stepsY.toDouble())
                            )
                        }
                    }
                }

                else -> Unit
            }

            lastSpan = span
            lastFocusX = focusX
            lastFocusY = focusY
            return
        }

        if (event.pointerCount != 1) return

        val x = event.x
        val y = event.y
        val dx = x - lastX
        val dy = y - lastY
        val distFromDown = hypot((x - downX).toDouble(), (y - downY).toDouble()).toFloat()

        when (gestureMode) {
            GestureMode.SINGLE_PENDING -> {
                if (distFromDown > touchSlop) {
                    handler.removeCallbacks(longPressRunnable)
                    singleTapSequence.reset()
                    if (touchMode == TouchInputMode.DIRECT_TOUCH) {
                        if (controlEnabled) {
                            val startNorm = coordinateMapper.viewToNormalized(downX, downY, clampOutside = false)
                                ?: return
                            gestureMode = GestureMode.DIRECT_DRAG
                            moveCursorImmediately(startNorm.x, startNorm.y)
                            emitMouseButton(InputEvent.BUTTON_LEFT, down = true)
                            val currNorm = coordinateMapper.viewToNormalized(x, y, clampOutside = true)
                            if (currNorm != null) {
                                cursorX = currNorm.x
                                cursorY = currNorm.y
                                enqueueMouseMove(currNorm.x, currNorm.y)
                            }
                        }
                    } else {
                        // Touchpad mode: tap-and-drag holds left button, normal drag moves virtual cursor
                        if (pendingTouchpadTapDrag) {
                            gestureMode = GestureMode.TOUCHPAD_DRAG
                            if (controlEnabled) {
                                sendMouseMoveImmediate(cursorX, cursorY)
                                emitMouseButton(InputEvent.BUTTON_LEFT, down = true)
                            }
                        } else {
                            gestureMode = GestureMode.TOUCHPAD_MOVE
                        }
                        moveVirtualCursor(x - downX, y - downY, now - downTimeMs)
                    }
                }
            }

            GestureMode.DIRECT_DRAG -> {
                if (controlEnabled) {
                    val norm = coordinateMapper.viewToNormalized(x, y, clampOutside = true)
                    if (norm != null) {
                        cursorX = norm.x
                        cursorY = norm.y
                        enqueueMouseMove(norm.x, norm.y)
                    }
                }
            }

            GestureMode.TOUCHPAD_MOVE, GestureMode.TOUCHPAD_DRAG -> {
                moveVirtualCursor(dx, dy, now - lastMoveTimeMs)
            }

            else -> Unit
        }

        lastX = x
        lastY = y
        lastMoveTimeMs = now
    }

    private fun handleTouchUp(event: MotionEvent, now: Long) {
        val elapsed = now - downTimeMs

        when (gestureMode) {
            GestureMode.SINGLE_PENDING -> {
                if (controlEnabled && elapsed <= longPressTimeoutMs) {
                    if (touchMode == TouchInputMode.DIRECT_TOUCH) {
                        val taps = singleTapSequence.register(now, event.x, event.y)
                        val tapped = coordinateMapper.viewToNormalized(event.x, event.y, clampOutside = false)
                        // Rapid repeat taps click the first tap's spot so the OS sees a
                        // true double-click even if the finger drifted a little.
                        val anchored = if (taps >= 2) {
                            coordinateMapper.viewToNormalized(
                                singleTapSequence.anchorX,
                                singleTapSequence.anchorY,
                                clampOutside = false,
                            )
                        } else {
                            null
                        }
                        val norm = anchored ?: tapped
                        if (norm != null) {
                            emitClickAt(norm.x, norm.y, InputEvent.BUTTON_LEFT)
                        }
                    } else {
                        // Touchpad single tap -> left click at virtual cursor
                        emitClickAt(cursorX, cursorY, InputEvent.BUTTON_LEFT)
                        lastTapUpTimeMs = now
                        lastTapX = event.x
                        lastTapY = event.y
                    }
                }
            }

            GestureMode.DIRECT_DRAG, GestureMode.TOUCHPAD_DRAG -> {
                if (controlEnabled) {
                    val finalPoint = if (gestureMode == GestureMode.DIRECT_DRAG &&
                        (event.x != lastX || event.y != lastY)
                    ) {
                        coordinateMapper.viewToNormalized(event.x, event.y, clampOutside = true)
                    } else {
                        null
                    }
                    if (finalPoint != null) {
                        moveCursorImmediately(finalPoint.x, finalPoint.y)
                    } else {
                        flushPendingMove(forceDrop = false)
                    }
                    emitMouseButton(InputEvent.BUTTON_LEFT, down = false)
                }
            }

            GestureMode.TWO_FINGER_PENDING -> {
                // Two-finger tap -> right click. A quick second two-finger tap
                // anchors on the first tap, giving a clean double right-click.
                if (controlEnabled && elapsed <= tapTimeoutMs && twoFingerMovedDistance <= touchSlop * 2f) {
                    val taps = twoFingerTapSequence.register(now, lastFocusX, lastFocusY)
                    val anchor = if (taps >= 2) {
                        coordinateMapper.viewToNormalized(
                            twoFingerTapSequence.anchorX,
                            twoFingerTapSequence.anchorY,
                            clampOutside = false,
                        )
                    } else {
                        null
                    }
                    if (touchMode == TouchInputMode.DIRECT_TOUCH) {
                        val norm = anchor ?: twoFingerStart
                        if (norm != null) {
                            emitClickAt(norm.x, norm.y, InputEvent.BUTTON_RIGHT)
                        }
                    } else {
                        emitClickAt(cursorX, cursorY, InputEvent.BUTTON_RIGHT)
                    }
                }
            }

            GestureMode.THREE_FINGER_PENDING -> {
                // Three-finger tap -> middle click. Normally resolved already on ACTION_POINTER_UP
                // when the grip broke; only a still-pending tracker may still become a tap.
                if (controlEnabled && threeFinger.isPending && elapsed <= tapTimeoutMs + 80L) {
                    emitClickAt(cursorX, cursorY, InputEvent.BUTTON_MIDDLE)
                }
            }

            GestureMode.THREE_FINGER_DRAG -> {
                if (controlEnabled) {
                    flushPendingMove(forceDrop = false)
                    emitMouseButton(InputEvent.BUTTON_MIDDLE, down = false)
                }
            }

            else -> Unit
        }

        gestureMode = GestureMode.NONE
        pendingTouchpadTapDrag = false
        maxPointerCount = 0
        threeFinger.reset()
        scrollAxis.reset()
    }

    private fun moveVirtualCursor(dxPx: Float, dyPx: Float, dtMs: Long) {
        val rect = coordinateMapper.transformedVideoRect()
        val next = TouchpadPointerMath.applyRelativeDelta(
            currentX = cursorX,
            currentY = cursorY,
            dxPx = dxPx,
            dyPx = dyPx,
            referenceWidthPx = if (rect.width > 0f) rect.width else 1080f,
            referenceHeightPx = if (rect.height > 0f) rect.height else 1920f,
            dtMs = dtMs,
        )
        cursorX = next.x
        cursorY = next.y
        notifyCursorChanged()
        if (controlEnabled) {
            enqueueMouseMove(cursorX, cursorY)
        }
    }

    private fun handleHardwareMouseEvent(event: MotionEvent): Boolean {
        if (!controlEnabled) return false

        val norm = coordinateMapper.viewToNormalized(
            event.x, event.y, clampOutside = lastMouseButtons.isNotEmpty(),
        )
        if (norm == null && event.actionMasked != MotionEvent.ACTION_CANCEL) return false
        if (norm != null) {
            cursorX = norm.x
            cursorY = norm.y
            notifyCursorChanged()
        }

        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE, MotionEvent.ACTION_HOVER_MOVE -> {
                if (norm != null) enqueueMouseMove(norm.x, norm.y)
                syncMouseButtonState(event.buttonState)
                return true
            }

            MotionEvent.ACTION_DOWN,
            MotionEvent.ACTION_UP,
            MotionEvent.ACTION_BUTTON_PRESS,
            MotionEvent.ACTION_BUTTON_RELEASE -> {
                if (norm != null) sendMouseMoveImmediate(norm.x, norm.y)
                syncMouseButtonState(event.buttonState)
                return true
            }

            MotionEvent.ACTION_CANCEL -> {
                flushPendingMove(forceDrop = true)
                syncMouseButtonState(0)
                return true
            }
        }
        return false
    }

    private fun syncMouseButtonState(buttonStateMask: Int) {
        val current = TouchpadPointerMath.extractPressedButtons(buttonStateMask)
        // Release buttons no longer pressed
        for (btn in lastMouseButtons) {
            if (btn !in current) {
                emitMouseButton(btn, down = false)
            }
        }
        // Press newly pressed buttons
        for (btn in current) {
            if (btn !in lastMouseButtons) {
                emitMouseButton(btn, down = true)
            }
        }
        lastMouseButtons = current
    }

    private fun isHardwareMouseEvent(event: MotionEvent): Boolean {
        if (event.isFromSource(InputDevice.SOURCE_MOUSE) ||
            event.isFromSource(InputDevice.SOURCE_MOUSE_RELATIVE)
        ) {
            return true
        }
        return event.pointerCount > 0 && event.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE
    }

    private fun emitClickAt(x: Double, y: Double, button: Int) {
        moveCursorImmediately(x, y)
        emitMouseButton(button, down = true)
        emitMouseButton(button, down = false)
    }

    private fun moveCursorImmediately(x: Double, y: Double) {
        cursorX = x
        cursorY = y
        notifyCursorChanged()
        sendMouseMoveImmediate(x, y)
    }

    private fun emitMouseButton(button: Int, down: Boolean) {
        onInputEvent(InputEvent.MouseButton(button = button, down = down))
    }

    private fun sendMouseMoveImmediate(x: Double, y: Double) {
        handler.removeCallbacks(flushMoveRunnable)
        moveFlushScheduled = false
        pendingMove = null
        lastMoveSentMs = SystemClock.uptimeMillis()
        onInputEvent(InputEvent.MouseMove(x = x, y = y, screen = screenProvider()))
    }

    private fun enqueueMouseMove(x: Double, y: Double) {
        val move = InputEvent.MouseMove(x = x, y = y, screen = screenProvider())
        val now = SystemClock.uptimeMillis()
        val elapsed = now - lastMoveSentMs
        if (elapsed >= MOUSE_MOVE_INTERVAL_MS) {
            handler.removeCallbacks(flushMoveRunnable)
            moveFlushScheduled = false
            pendingMove = null
            lastMoveSentMs = now
            onInputEvent(move)
        } else {
            pendingMove = move
            // Keep the already scheduled flush: re-posting on every event would
            // starve the pending sample under continuous high-rate input.
            if (!moveFlushScheduled) {
                moveFlushScheduled = true
                handler.postDelayed(flushMoveRunnable, (MOUSE_MOVE_INTERVAL_MS - elapsed).coerceAtLeast(1L))
            }
        }
    }

    private fun flushPendingMove(forceDrop: Boolean) {
        handler.removeCallbacks(flushMoveRunnable)
        moveFlushScheduled = false
        val pending = pendingMove
        pendingMove = null
        if (!forceDrop && pending != null && controlEnabled) {
            lastMoveSentMs = SystemClock.uptimeMillis()
            onInputEvent(pending)
        }
    }

    private fun cancelActiveTouchGestures() {
        handler.removeCallbacks(longPressRunnable)
        if (controlEnabled) {
            if (gestureMode == GestureMode.DIRECT_DRAG || gestureMode == GestureMode.TOUCHPAD_DRAG) {
                emitMouseButton(InputEvent.BUTTON_LEFT, down = false)
            }
            if (gestureMode == GestureMode.THREE_FINGER_DRAG) {
                emitMouseButton(InputEvent.BUTTON_MIDDLE, down = false)
            }
        }
        gestureMode = GestureMode.NONE
        pendingTouchpadTapDrag = false
        maxPointerCount = 0
        threeFinger.reset()
        twoFingerStart = null
        singleTapSequence.reset()
        twoFingerTapSequence.reset()
        scrollAxis.reset()
    }

    private fun notifyCursorChanged() {
        onCursorChanged(currentCursorState())
    }

    private fun pointerSpan(event: MotionEvent): Float {
        if (event.pointerCount < 2) return 0f
        return hypot(
            (event.getX(0) - event.getX(1)).toDouble(),
            (event.getY(0) - event.getY(1)).toDouble(),
        ).toFloat()
    }

    /** Mean position of all active pointers, used by three-finger drag. */
    private fun pointerCentroid(event: MotionEvent): Pair<Float, Float> {
        val count = event.pointerCount.coerceAtLeast(1)
        var sumX = 0f
        var sumY = 0f
        for (index in 0 until count) {
            sumX += event.getX(index)
            sumY += event.getY(index)
        }
        return (sumX / count) to (sumY / count)
    }

    /** Mean position of the pointers that remain when pointer [excludedIndex] lifts. */
    private fun pointerCentroidExcluding(event: MotionEvent, excludedIndex: Int): Pair<Float, Float> {
        var sumX = 0f
        var sumY = 0f
        var count = 0
        for (index in 0 until event.pointerCount) {
            if (index == excludedIndex) continue
            sumX += event.getX(index)
            sumY += event.getY(index)
            count++
        }
        if (count == 0) return lastFocusX to lastFocusY
        return (sumX / count) to (sumY / count)
    }

    companion object {
        private const val MOUSE_MOVE_INTERVAL_MS = 2L // ~500 Hz coalescing
    }
}
