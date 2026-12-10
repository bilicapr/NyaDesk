package com.nyadesk.android.controller

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.text.InputType
import android.util.AttributeSet
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.TouchInputMode
import kotlin.math.roundToInt

/**
 * Remote desktop video and input for the Android platform view.
 *
 * Embeds a hardware-composited [SurfaceView] (sized to aspect-ratio FitCenter and transformed
 * via hardware `scaleX/scaleY/translationX/translationY` for pinch-to-zoom & pan) plus a
 * crisp transparent overlay rendering the virtual cursor in [TouchInputMode.TOUCHPAD] mode.
 */
class RemoteSurfaceView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : FrameLayout(context, attrs) {

    private val coordinateMapper = CoordinateMapper(minScale = 1f, maxScale = 10f)
    private val keyboardMapper = KeyboardInputMapper()

    private val surfaceView: SurfaceView
    private val cursorOverlay: VirtualCursorOverlayView
    private val touchController: TouchInputController
    private val mouseBar: VirtualMouseBarView
    private var mouseBarRequested = false

    private var boundController: ControllerSessionManager? = null
    private var boundSessionId: String? = null
    private var attachedSurface: Surface? = null
    private var surfaceSuspended: Boolean = false
    private var lastReportedZoom: Float = 1f

    /**
     * Optional callback invoked whenever pinch-zoom scale changes (e.g., to show a zoom badge or reset button).
     */
    var onZoomChanged: ((Float) -> Unit)? = null

    val currentZoomScale: Float
        get() = coordinateMapper.scale

    private val surfaceCallback = object : SurfaceHolder.Callback {
        override fun surfaceCreated(holder: SurfaceHolder) {
            attachSurface(holder.surface)
        }

        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
            attachSurface(holder.surface)
        }

        override fun surfaceDestroyed(holder: SurfaceHolder) {
            setControlEnabled(false)
            detachSurface()
        }
    }

    init {
        setBackgroundColor(Color.BLACK)
        clipChildren = true
        clipToPadding = true
        isFocusable = true
        isFocusableInTouchMode = true

        surfaceView = SurfaceView(context).apply {
            layoutParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT, Gravity.CENTER)
            holder.addCallback(surfaceCallback)
        }
        addView(surfaceView)

        cursorOverlay = VirtualCursorOverlayView(context).apply {
            layoutParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT)
            isClickable = false
            isFocusable = false
        }
        addView(cursorOverlay)

        touchController = TouchInputController(
            context = context,
            coordinateMapper = coordinateMapper,
            onInputEvent = { ev -> dispatchInput(ev) },
            onTransformChanged = { applySurfaceTransform() },
            onCursorChanged = { state -> updateCursorOverlay(state) },
            screenProvider = {
                (boundController as? DefaultControllerSessionManager)?.currentScreen ?: 0
            },
        ).apply { controlEnabled = false }

        mouseBar = VirtualMouseBarView(context).apply {
            layoutParams = LayoutParams(
                LayoutParams.WRAP_CONTENT,
                LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.START,
            )
            visibility = View.GONE
            onRelativeMove = { dx, dy, dt -> touchController.moveCursorRelative(dx, dy, dt) }
            onClick = { button -> touchController.clickMouse(button) }
            onWheel = { steps -> touchController.scrollWheel(steps) }
        }
        addView(mouseBar)
    }

    /**
     * Binds this view to [controller], wiring Surface lifecycle, video size, touch mode,
     * and input forwarding. Rebinding the same controller keeps the current surface.
     */
    fun bind(controller: ControllerSessionManager, sessionId: String) {
        if (boundController === controller && boundSessionId == sessionId) return
        unbind()
        boundController = controller
        boundSessionId = sessionId
        surfaceSuspended = false
        keepScreenOn = true

        updateSession(controller.state.value)
    }

    fun unbind() {
        if (boundController == null) return
        mouseBarRequested = false
        updateMouseBarVisibility()
        setControlEnabled(false)
        detachSurface()
        boundController = null
        boundSessionId = null
        surfaceSuspended = false
        keepScreenOn = false
    }

    fun updateSession(state: ControllerSessionState) {
        if (state.sessionId != boundSessionId || !state.canView) {
            setControlEnabled(false)
            detachSurface()
            return
        }
        setVideoSize(state.videoWidth, state.videoHeight)
        setTouchMode(state.touchMode)
        setControlEnabled(state.canControl && state.videoReady)
        if (isAttachedToWindow && !surfaceSuspended) attachSurface(surfaceView.holder.surface)
    }

    /**
     * Stops rendering while the app is backgrounded (outside PiP). The session itself
     * keeps running in [ControllerForegroundService].
     */
    fun suspendSurface() {
        surfaceSuspended = true
        setControlEnabled(false)
        detachSurface()
    }

    /** Reattaches the decoder to the current SurfaceView surface; manager requests a fresh IDR. */
    fun resumeSurface() {
        if (!surfaceSuspended) return
        surfaceSuspended = false
        if (isAttachedToWindow) attachSurface(surfaceView.holder.surface)
    }

    private fun attachSurface(surface: Surface?) {
        if (surfaceSuspended) return
        val controller = boundController ?: return
        val sessionId = boundSessionId ?: return
        val state = controller.state.value
        if (state.sessionId != sessionId || !state.canView) return
        if (surface == null || !surface.isValid || attachedSurface === surface) return
        if (controller.attachSurface(surface, sessionId)) attachedSurface = surface
    }

    private fun detachSurface() {
        val surface = attachedSurface ?: return
        attachedSurface = null
        // Identity-aware: a stale platform view disposed after Activity/engine recreation
        // must not detach the surface that a newer view has already attached.
        boundController?.detachSurfaceIfCurrent(surface, boundSessionId)
    }

    fun setVideoSize(width: Int, height: Int) {
        if (width == coordinateMapper.videoWidth && height == coordinateMapper.videoHeight) return
        coordinateMapper.setVideoSize(width, height)
        layoutInnerSurface()
        applySurfaceTransform()
    }

    fun setTouchMode(mode: TouchInputMode) {
        touchController.touchMode = mode
        updateCursorOverlay(touchController.currentCursorState())
    }

    fun setControlEnabled(enabled: Boolean) {
        if (touchController.controlEnabled == enabled) return
        touchController.controlEnabled = enabled
        if (!enabled) releaseInputs()
        updateMouseBarVisibility()
    }

    /** Shows or hides the floating mouse bar; it only appears while control is enabled. */
    fun setMouseBarVisible(visible: Boolean) {
        mouseBarRequested = visible
        updateMouseBarVisibility()
    }

    val mouseBarVisible: Boolean
        get() = mouseBarRequested

    private fun updateMouseBarVisibility() {
        val show = mouseBarRequested && touchController.controlEnabled
        touchController.cursorRequested = show
        mouseBar.isEnabled = show
        if (show) {
            if (mouseBar.visibility != View.VISIBLE) {
                mouseBar.visibility = View.VISIBLE
                mouseBar.bringToFront()
                mouseBar.post { mouseBar.placeIfUnset() }
            }
        } else {
            mouseBar.visibility = View.GONE
        }
    }

    fun clickMouse(button: Int): Boolean = canSendInput() && touchController.clickMouse(button)

    fun scrollMouse(direction: Int): Boolean = canSendInput() && touchController.scrollMouse(direction)

    fun releaseInputs() {
        touchController.resetState()
        keyboardMapper.drainReleaseEvents()
        boundController?.releaseAllInputs(boundSessionId)
    }

    fun resetZoom() {
        coordinateMapper.resetTransform()
        applySurfaceTransform()
    }

    fun showSoftKeyboard() {
        requestFocus()
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT)
    }

    fun hideSoftKeyboard() {
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.hideSoftInputFromWindow(windowToken, 0)
    }

    fun requestPointerCaptureIfSupported(): Boolean {
        if (!hasWindowFocus()) requestFocus()
        return runCatching {
            requestPointerCapture()
            true
        }.getOrDefault(false)
    }

    fun releasePointerCaptureIfSupported() {
        runCatching { releasePointerCapture() }
    }

    /**
     * Public hook allowing `MainActivity` or Compose key handlers to forward hardware [KeyEvent]s.
     */
    fun handleKeyEvent(event: KeyEvent): Boolean {
        if (!canSendInput()) return false
        return keyboardMapper.handleAndroidKeyEvent(event) { ev -> dispatchInput(ev) }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        coordinateMapper.setViewSize(w.toFloat(), h.toFloat())
        layoutInnerSurface()
        applySurfaceTransform()
        if (mouseBar.visibility == View.VISIBLE) mouseBar.placeIfUnset()
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN && !hasFocus()) {
            requestFocus()
        }
        return touchController.onTouchEvent(this, event) || super.onTouchEvent(event)
    }

    override fun onHoverEvent(event: MotionEvent): Boolean {
        return touchController.onHoverEvent(event) || super.onHoverEvent(event)
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        return touchController.onGenericMotionEvent(event) || super.onGenericMotionEvent(event)
    }

    override fun onCapturedPointerEvent(event: MotionEvent): Boolean {
        return touchController.onCapturedPointerEvent(event) || super.onCapturedPointerEvent(event)
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        return handleKeyEvent(event) || super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        return handleKeyEvent(event) || super.onKeyUp(keyCode, event)
    }

    @Suppress("DEPRECATION")
    override fun onKeyMultiple(keyCode: Int, repeatCount: Int, event: KeyEvent): Boolean {
        return handleKeyEvent(event) || super.onKeyMultiple(keyCode, repeatCount, event)
    }

    override fun onCheckIsTextEditor(): Boolean = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_FULLSCREEN
        return RemoteImeInputConnection(this)
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) releaseInputs()
    }

    override fun onFocusChanged(gainFocus: Boolean, direction: Int, previouslyFocusedRect: Rect?) {
        super.onFocusChanged(gainFocus, direction, previouslyFocusedRect)
        if (!gainFocus) releaseInputs()
    }

    override fun onDetachedFromWindow() {
        setControlEnabled(false)
        detachSurface()
        super.onDetachedFromWindow()
    }

    private fun canSendInput(): Boolean {
        val state = boundController?.state?.value ?: return false
        return touchController.controlEnabled && attachedSurface != null &&
            state.sessionId == boundSessionId && state.canControl && state.videoReady
    }

    private fun dispatchInput(event: InputEvent) {
        if (canSendInput()) boundController?.sendInput(event, boundSessionId)
    }

    private fun layoutInnerSurface() {
        val base = coordinateMapper.baseVideoRect()
        val targetW = base.width.roundToInt().coerceAtLeast(1)
        val targetH = base.height.roundToInt().coerceAtLeast(1)
        val lp = surfaceView.layoutParams as? LayoutParams ?: LayoutParams(targetW, targetH, Gravity.CENTER)
        if (lp.width != targetW || lp.height != targetH || lp.gravity != Gravity.CENTER) {
            lp.width = targetW
            lp.height = targetH
            lp.gravity = Gravity.CENTER
            surfaceView.layoutParams = lp
        }
    }

    private fun applySurfaceTransform() {
        surfaceView.scaleX = coordinateMapper.scale
        surfaceView.scaleY = coordinateMapper.scale
        surfaceView.translationX = coordinateMapper.panX
        surfaceView.translationY = coordinateMapper.panY

        updateCursorOverlay(touchController.currentCursorState())

        val zoom = coordinateMapper.scale
        if (kotlin.math.abs(zoom - lastReportedZoom) > 0.005f) {
            lastReportedZoom = zoom
            onZoomChanged?.invoke(zoom)
        }
    }

    private fun updateCursorOverlay(state: VirtualCursorState) {
        if (!state.visible) {
            cursorOverlay.updateCursor(visible = false, x = 0f, y = 0f)
            return
        }
        val pt = coordinateMapper.normalizedToView(state.x, state.y)
        cursorOverlay.updateCursor(visible = true, x = pt.x, y = pt.y)
    }

    /**
     * Bridges Android soft keyboard (IME) text commits and editing keys to NyaDesk `key_text` / `key`.
     */
    private inner class RemoteImeInputConnection(targetView: View) : BaseInputConnection(targetView, false) {
        // Composing text stays local until the IME commits it, so pinyin candidates
        // never leak individual letters to the remote desktop.
        private var composing: String = ""

        override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean {
            composing = text?.toString().orEmpty()
            return true
        }

        override fun setComposingRegion(start: Int, end: Int): Boolean = true

        override fun finishComposingText(): Boolean {
            val pending = composing
            composing = ""
            if (pending.isNotEmpty()) dispatchInput(InputEvent.KeyText(pending))
            return true
        }

        override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
            composing = ""
            if (!text.isNullOrEmpty()) {
                dispatchInput(InputEvent.KeyText(text.toString()))
            }
            return true
        }

        override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
            if (!canSendInput()) return true
            var before = beforeLength.coerceIn(0, 32)
            // Backspacing inside an uncommitted composition must not delete remote text.
            if (composing.isNotEmpty() && before > 0) {
                val consumed = minOf(before, composing.length)
                composing = composing.dropLast(consumed)
                before -= consumed
            }
            repeat(before) {
                sendSingleHidKey(HidKeyMap.HID_BACKSPACE)
            }
            repeat(afterLength.coerceIn(0, 32)) {
                sendSingleHidKey(HidKeyMap.HID_DELETE)
            }
            return true
        }

        override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean =
            deleteSurroundingText(beforeLength, afterLength)

        override fun sendKeyEvent(event: KeyEvent): Boolean {
            if (handleKeyEvent(event)) return true
            return super.sendKeyEvent(event)
        }

        override fun performEditorAction(editorAction: Int): Boolean {
            if (canSendInput()) {
                sendSingleHidKey(HidKeyMap.HID_ENTER)
            }
            return true
        }

        private fun sendSingleHidKey(hidCode: Int) {
            dispatchInput(InputEvent.Key(code = hidCode, down = true))
            dispatchInput(InputEvent.Key(code = hidCode, down = false))
        }
    }

    /**
     * Lightweight overlay drawing a crisp desktop-style pointer in Touchpad mode.
     */
    private class VirtualCursorOverlayView(context: Context) : View(context) {
        private var cursorVisible = false
        private var cursorX = 0f
        private var cursorY = 0f

        private val density = context.resources.displayMetrics.density
        private val cursorPath = Path()

        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(230, 18, 22, 30)
            style = Paint.Style.STROKE
            strokeWidth = 2f * density
            strokeJoin = Paint.Join.ROUND
        }

        fun updateCursor(visible: Boolean, x: Float, y: Float) {
            if (cursorVisible == visible && cursorX == x && cursorY == y) return
            cursorVisible = visible
            cursorX = x
            cursorY = y
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            if (!cursorVisible) return
            val s = 18f * density
            cursorPath.reset()
            cursorPath.moveTo(cursorX, cursorY)
            cursorPath.lineTo(cursorX, cursorY + s)
            cursorPath.lineTo(cursorX + s * 0.28f, cursorY + s * 0.74f)
            cursorPath.lineTo(cursorX + s * 0.48f, cursorY + s * 1.12f)
            cursorPath.lineTo(cursorX + s * 0.64f, cursorY + s * 1.04f)
            cursorPath.lineTo(cursorX + s * 0.44f, cursorY + s * 0.67f)
            cursorPath.lineTo(cursorX + s * 0.76f, cursorY + s * 0.67f)
            cursorPath.close()

            canvas.drawPath(cursorPath, fillPaint)
            canvas.drawPath(cursorPath, strokePaint)
        }
    }
}
