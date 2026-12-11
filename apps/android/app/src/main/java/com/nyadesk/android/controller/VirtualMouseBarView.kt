package com.nyadesk.android.controller

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.util.AttributeSet
import android.view.MotionEvent
import android.view.View
import com.nyadesk.android.core.InputEvent
import kotlin.math.roundToInt

/**
 * Floating mini mouse for touch-only sessions.
 *
 * - L/M/R buttons fire clicks; the right strip is a wheel (10dp per notch, keeps
 *   scrolling even when the finger leaves the widget); the lower pad sends raw
 *   relative pointer motion; the grip repositions the bar.
 */
class VirtualMouseBarView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : View(context, attrs) {

    var onRelativeMove: ((dxPx: Float, dyPx: Float, dtMs: Long) -> Unit)? = null
    var onClick: ((button: Int) -> Unit)? = null
    var onWheel: ((steps: Int) -> Unit)? = null

    private val density = resources.displayMetrics.density.coerceAtLeast(1f)
    private val barWidthPx = BAR_WIDTH_DP * density
    private val barHeightPx = BAR_HEIGHT_DP * density
    private val gripSize = 22f * density
    private val wheelWidth = 30f * density
    private val buttonHeight = 26f * density
    private val corner = 12f * density
    private val wheelAccumulator = TouchGestureMath.WheelStepAccumulator(
        pixelsPerStep = 10f * density,
        maxStepsPerEvent = MAX_WHEEL_STEPS_EVENT,
    )

    private val backgroundPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(214, 16, 22, 32)
    }
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = Color.argb(110, 255, 255, 255)
    }
    private val buttonPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(42, 255, 255, 255)
    }
    private val activePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(200, 86, 166, 255)
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = 10f * density
        textAlign = Paint.Align.CENTER
    }
    private val glyphPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(190, 255, 255, 255)
    }

    private val buttonCodes = intArrayOf(
        InputEvent.BUTTON_LEFT,
        InputEvent.BUTTON_MIDDLE,
        InputEvent.BUTTON_RIGHT,
    )
    private val buttonLabels = arrayOf("L", "M", "R")
    private val buttonRects = Array(3) { RectF() }
    private val gripRect = RectF()
    private val wheelRect = RectF()
    private val glyphPath = Path()

    private enum class TouchMode { NONE, DRAG, BUTTON, WHEEL, SLIDE }

    private var touchMode = TouchMode.NONE
    private var activeButton = -1
    private var lastTouchX = 0f
    private var lastTouchY = 0f
    private var lastRawX = 0f
    private var lastRawY = 0f
    private var lastTouchTime = 0L
    private var hasUserPosition = false

    init {
        isClickable = true
        isFocusable = false
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(
            View.resolveSize(barWidthPx.roundToInt(), widthMeasureSpec),
            View.resolveSize(barHeightPx.roundToInt(), heightMeasureSpec),
        )
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        layoutRegions()
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        clampToParent()
    }

    /** Places the bar near the bottom-right corner until the user drags it. */
    fun placeIfUnset() {
        val host = parent as? View ?: return
        if (host.width <= 0 || host.height <= 0 || width <= 0 || height <= 0) return
        if (!hasUserPosition) {
            val margin = 12f * density
            translationX = (host.width - width - margin).coerceAtLeast(0f)
            translationY = (host.height - height - margin).coerceAtLeast(0f)
        }
        clampToParent()
    }

    private fun clampToParent() {
        val host = parent as? View ?: return
        if (host.width <= 0 || host.height <= 0) return
        val maxX = (host.width - width).coerceAtLeast(0).toFloat()
        val maxY = (host.height - height).coerceAtLeast(0).toFloat()
        translationX = translationX.coerceIn(0f, maxX)
        translationY = translationY.coerceIn(0f, maxY)
    }

    private fun layoutRegions() {
        val w = width.toFloat()
        val h = height.toFloat()
        gripRect.set(0f, 0f, gripSize, gripSize)

        val wheelLeft = (w - wheelWidth).coerceAtLeast(gripSize + 24f * density)
        wheelRect.set(wheelLeft, 0f, w, h)

        val buttonLeft = gripSize + 2f * density
        val buttonRight = (wheelLeft - 2f * density).coerceAtLeast(buttonLeft + 1f)
        val buttonWidth = ((buttonRight - buttonLeft) / 3f).coerceAtLeast(1f)
        for (index in 0..2) {
            val left = buttonLeft + index * buttonWidth
            buttonRects[index].set(left, 3f * density, left + buttonWidth - 2f * density, buttonHeight)
        }
    }

    private fun hitButton(x: Float, y: Float): Int {
        for (index in 0..2) {
            if (buttonRects[index].contains(x, y)) return index
        }
        return -1
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!isEnabled) return false
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                layoutRegions()
                parent?.requestDisallowInterceptTouchEvent(true)
                lastTouchX = event.x
                lastTouchY = event.y
                lastRawX = event.rawX
                lastRawY = event.rawY
                lastTouchTime = event.eventTime
                wheelAccumulator.reset()
                activeButton = -1
                touchMode = when {
                    gripRect.contains(event.x, event.y) -> TouchMode.DRAG
                    wheelRect.contains(event.x, event.y) -> TouchMode.WHEEL
                    else -> {
                        val button = hitButton(event.x, event.y)
                        if (button >= 0) {
                            activeButton = button
                            TouchMode.BUTTON
                        } else {
                            TouchMode.SLIDE
                        }
                    }
                }
                invalidate()
                return true
            }

            MotionEvent.ACTION_POINTER_DOWN -> return true

            MotionEvent.ACTION_MOVE -> {
                when (touchMode) {
                    TouchMode.DRAG -> {
                        // Screen coordinates avoid feedback from moving the view itself.
                        translationX += event.rawX - lastRawX
                        translationY += event.rawY - lastRawY
                        hasUserPosition = true
                        clampToParent()
                    }

                    TouchMode.WHEEL -> {
                        val steps = wheelAccumulator.accumulate(lastTouchY - event.y)
                        if (steps != 0) onWheel?.invoke(steps)
                    }

                    TouchMode.SLIDE -> {
                        val dx = event.x - lastTouchX
                        val dy = event.y - lastTouchY
                        if (dx != 0f || dy != 0f) {
                            val dt = (event.eventTime - lastTouchTime).coerceIn(2L, 64L)
                            onRelativeMove?.invoke(dx, dy, dt)
                        }
                    }

                    TouchMode.BUTTON, TouchMode.NONE -> Unit
                }
                lastTouchX = event.x
                lastTouchY = event.y
                lastRawX = event.rawX
                lastRawY = event.rawY
                lastTouchTime = event.eventTime
                return true
            }

            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (event.actionMasked == MotionEvent.ACTION_UP && touchMode == TouchMode.BUTTON) {
                    if (hitButton(event.x, event.y) == activeButton && activeButton >= 0) {
                        onClick?.invoke(buttonCodes[activeButton])
                    }
                }
                touchMode = TouchMode.NONE
                activeButton = -1
                parent?.requestDisallowInterceptTouchEvent(false)
                invalidate()
                return true
            }
        }
        return false
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        canvas.drawRoundRect(0f, 0f, w, h, corner, corner, backgroundPaint)
        canvas.drawRoundRect(0f, 0f, w, h, corner, corner, borderPaint)

        // Grip: six dots.
        for (row in 0..1) {
            for (col in 0..2) {
                canvas.drawCircle(
                    6f * density + col * 5f * density,
                    6f * density + row * 6f * density,
                    1.4f * density,
                    glyphPaint,
                )
            }
        }

        for (index in 0..2) {
            val rect = buttonRects[index]
            val paint = if (touchMode == TouchMode.BUTTON && activeButton == index) activePaint else buttonPaint
            canvas.drawRoundRect(rect, 6f * density, 6f * density, paint)
            val baseline = rect.centerY() - (labelPaint.ascent() + labelPaint.descent()) * 0.5f
            canvas.drawText(buttonLabels[index], rect.centerX(), baseline, labelPaint)
        }

        val wheelPaint = if (touchMode == TouchMode.WHEEL) activePaint else buttonPaint
        canvas.drawRoundRect(wheelRect, 8f * density, 8f * density, wheelPaint)
        drawChevron(canvas, wheelRect.centerX(), wheelRect.centerY() - 12f * density, up = true)
        drawChevron(canvas, wheelRect.centerX(), wheelRect.centerY() + 12f * density, up = false)
    }

    private fun drawChevron(canvas: Canvas, cx: Float, cy: Float, up: Boolean) {
        val half = 5f * density
        val depth = 4f * density
        glyphPath.reset()
        if (up) {
            glyphPath.moveTo(cx - half, cy + depth)
            glyphPath.lineTo(cx, cy - depth)
            glyphPath.lineTo(cx + half, cy + depth)
        } else {
            glyphPath.moveTo(cx - half, cy - depth)
            glyphPath.lineTo(cx, cy + depth)
            glyphPath.lineTo(cx + half, cy - depth)
        }
        glyphPath.close()
        canvas.drawPath(glyphPath, glyphPaint)
    }

    private companion object {
        const val BAR_WIDTH_DP = 148f
        const val BAR_HEIGHT_DP = 72f
        const val MAX_WHEEL_STEPS_EVENT = 8
    }
}
