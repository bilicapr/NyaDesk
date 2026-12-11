package com.nyadesk.android.host

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ComponentName
import android.content.Context
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.ArrayDeque
import java.util.concurrent.Executors

/**
 * Android [AccessibilityService] singleton bridge executing remote touch gestures,
 * global navigation actions, and focused editable text injection for authorized host sessions.
 */
class NyaDeskAccessibilityService : AccessibilityService() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val gestureQueue = ArrayDeque<PendingGesture>()
    private var gestureInFlight = false

    /** Monotonic token so late callbacks/timeouts cannot finish a newer gesture. */
    private var gestureGeneration = 0
    private var gestureTimeout: Runnable? = null

    // Text / edit-key injection walks the accessibility tree (BFS over all windows' nodes).
    // Run it on a dedicated worker so remote typing cannot stall the main thread.
    private val nodeEditExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "nyadesk-a11y-edit").apply { isDaemon = true }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        _isConnected.value = true
        Log.i(TAG, "NyaDeskAccessibilityService connected")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Passive listener: we query active window focus on demand during input injection.
    }

    override fun onInterrupt() {
        cancelPendingGestures()
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        clearServiceInstance()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        clearServiceInstance()
        nodeEditExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun clearServiceInstance() {
        cancelPendingGestures()
        if (instance === this) {
            instance = null
        }
        _isConnected.value = false
        Log.i(TAG, "NyaDeskAccessibilityService disconnected")
    }

    fun executeAction(action: HostInputAction) {
        when (action) {
            is HostInputAction.InsertText, is HostInputAction.EditKey -> submitNodeEdit(action)
            else -> mainHandler.post { dispatchOnMainThread(action) }
        }
    }

    private fun dispatchOnMainThread(action: HostInputAction) {
        when (action) {
            is HostInputAction.Tap -> enqueueStroke(
                startX = action.x,
                startY = action.y,
                endX = action.x,
                endY = action.y,
                durationMs = action.durationMs,
                tapX = action.x,
                tapY = action.y,
            )
            is HostInputAction.LongPress -> enqueueStroke(
                startX = action.x,
                startY = action.y,
                endX = action.x,
                endY = action.y,
                durationMs = action.durationMs,
            )
            is HostInputAction.Drag -> enqueueStroke(
                startX = action.startX,
                startY = action.startY,
                endX = action.endX,
                endY = action.endY,
                durationMs = action.durationMs,
            )
            is HostInputAction.ScrollSwipe -> enqueueStroke(
                startX = action.startX,
                startY = action.startY,
                endX = action.endX,
                endY = action.endY,
                durationMs = action.durationMs,
            )
            is HostInputAction.GlobalAction -> executeGlobalAction(action.action)
            // InsertText / EditKey are handled on the node-edit worker (see submitNodeEdit).
            is HostInputAction.InsertText, is HostInputAction.EditKey -> Unit
        }
    }

    private fun submitNodeEdit(action: HostInputAction) {
        runCatching {
            nodeEditExecutor.execute {
                when (action) {
                    is HostInputAction.InsertText -> insertTextIntoFocusedNode(action.text)
                    is HostInputAction.EditKey -> executeEditAction(action.action)
                    else -> Unit
                }
            }
        }.onFailure { Log.w(TAG, "Node edit task rejected: ${it.message}") }
    }

    fun performGlobalLockScreen() {
        mainHandler.post {
            executeGlobalAction(HostGlobalAction.LOCK_SCREEN)
        }
    }

    fun cancelPendingGestures() {
        mainHandler.post {
            gestureGeneration++
            cancelGestureTimeout()
            gestureQueue.clear()
            gestureInFlight = false
        }
    }

    private fun enqueueStroke(
        startX: Float,
        startY: Float,
        endX: Float,
        endY: Float,
        durationMs: Long,
        tapX: Float? = null,
        tapY: Float? = null,
    ) {
        val safeDuration = durationMs.coerceIn(1L, MAX_GESTURE_DURATION_MS)
        val path = Path().apply {
            moveTo(startX.coerceAtLeast(0f), startY.coerceAtLeast(0f))
            if (endX != startX || endY != startY) {
                lineTo(endX.coerceAtLeast(0f), endY.coerceAtLeast(0f))
            }
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, safeDuration)
        val gesture = GestureDescription.Builder()
            .addStroke(stroke)
            .build()

        // Bound queue size to prevent input lag buildup under high-rate wheel/drag bursts.
        while (gestureQueue.size >= MAX_PENDING_GESTURES) {
            gestureQueue.pollFirst()
        }
        gestureQueue.addLast(PendingGesture(gesture, tapX, tapY))
        pumpGestureQueue()
    }

    private fun pumpGestureQueue() {
        if (gestureInFlight) return
        val next = gestureQueue.pollFirst() ?: return
        dispatchPendingGesture(next)
    }

    private fun dispatchPendingGesture(pending: PendingGesture) {
        gestureInFlight = true
        val generation = ++gestureGeneration
        scheduleGestureTimeout(generation, pending)
        val accepted = runCatching {
            dispatchGesture(
                pending.description,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        if (generation != gestureGeneration) return
                        finishGestureDispatch()
                        pumpGestureQueue()
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        if (generation != gestureGeneration) return
                        finishGestureDispatch()
                        handleGestureCancelled(pending)
                    }
                },
                mainHandler,
            )
        }.getOrDefault(false)

        if (!accepted) {
            finishGestureDispatch()
            Log.w(TAG, "dispatchGesture rejected; dropping stroke (queued=${gestureQueue.size})")
            pumpGestureQueue()
        }
    }

    private fun finishGestureDispatch() {
        cancelGestureTimeout()
        gestureInFlight = false
    }

    /**
     * A background host can have gestures silently discarded: dispatchGesture() returns true
     * but neither onCompleted nor onCancelled ever fires. Without this watchdog the queue stays
     * stuck forever, so reset it and stop retrying.
     */
    private fun scheduleGestureTimeout(generation: Int, pending: PendingGesture) {
        cancelGestureTimeout()
        val timeout = Runnable {
            if (generation != gestureGeneration || !gestureInFlight) return@Runnable
            gestureTimeout = null
            // Invalidate the token so a late callback for this dropped gesture is ignored.
            gestureGeneration++
            gestureInFlight = false
            val dropped = gestureQueue.size
            gestureQueue.clear()
            Log.w(
                TAG,
                "Gesture callback missing after ${GESTURE_CALLBACK_TIMEOUT_MS}ms; " +
                    "assuming dropped by system (cleared queued=$dropped)",
            )
            val x = pending.tapX
            val y = pending.tapY
            if (x != null && y != null) {
                tryTapFallback(x, y, source = "timeout")
            }
        }
        gestureTimeout = timeout
        mainHandler.postDelayed(timeout, GESTURE_CALLBACK_TIMEOUT_MS)
    }

    private fun cancelGestureTimeout() {
        gestureTimeout?.let { mainHandler.removeCallbacks(it) }
        gestureTimeout = null
    }

    private fun handleGestureCancelled(pending: PendingGesture) {
        val x = pending.tapX
        val y = pending.tapY
        if (x == null || y == null) {
            // Long press / drag / scroll keep the gesture path: drop this stroke and continue.
            pumpGestureQueue()
            return
        }
        if (tryTapFallback(x, y, source = "cancelled")) {
            pumpGestureQueue()
            return
        }
        if (!pending.retried) {
            Log.w(TAG, "Node click fallback failed; re-dispatching tap once at ($x, $y)")
            dispatchPendingGesture(pending.copy(retried = true))
        } else {
            Log.w(TAG, "Tap dropped after node fallback and one retry at ($x, $y)")
            pumpGestureQueue()
        }
    }

    /**
     * Fallback for a single tap the gesture pipeline cancelled/dropped: click the deepest
     * enabled clickable node containing the point. Runs on the main handler (result callbacks
     * and watchdog both post there), so window traversal is safe.
     */
    private fun tryTapFallback(x: Float, y: Float, source: String): Boolean {
        val target = findDeepestClickableNode(x, y)
            ?: run {
                Log.w(TAG, "Tap fallback ($source) found no clickable node at ($x, $y)")
                return false
            }
        return try {
            val clicked = runCatching {
                target.performAction(AccessibilityNodeInfo.ACTION_CLICK)
            }.getOrDefault(false)
            if (clicked) {
                Log.i(TAG, "Tap fallback ($source) clicked node at ($x, $y)")
            }
            clicked
        } finally {
            recycleCompat(target)
        }
    }

    /**
     * Walks every window's tree breadth-first and returns the deepest enabled, clickable node
     * whose screen bounds contain ([x], [y]). The caller owns the result and must recycle it.
     */
    private fun findDeepestClickableNode(x: Float, y: Float): AccessibilityNodeInfo? {
        val windowList: List<AccessibilityWindowInfo> =
            runCatching { windows }.getOrNull().orEmpty()
        if (windowList.isEmpty()) return null
        val px = x.toInt()
        val py = y.toInt()
        val queue = ArrayDeque<TraversalNode>()
        for (window in windowList) {
            val root = runCatching { window.root }.getOrNull() ?: continue
            queue.addLast(TraversalNode(root, depth = 0))
        }
        var best: AccessibilityNodeInfo? = null
        var bestDepth = -1
        var visited = 0
        val bounds = Rect()
        try {
            while (queue.isNotEmpty() && visited < MAX_TRAVERSAL_NODES) {
                val current = queue.pollFirst() ?: continue
                val node = current.node
                visited++
                if (current.depth < MAX_TRAVERSAL_DEPTH) {
                    val childCount = runCatching { node.childCount }.getOrDefault(0)
                    for (i in 0 until childCount) {
                        runCatching { node.getChild(i) }.getOrNull()?.let {
                            queue.addLast(TraversalNode(it, current.depth + 1))
                        }
                    }
                }
                val inside = runCatching {
                    node.getBoundsInScreen(bounds)
                    bounds.contains(px, py)
                }.getOrDefault(false)
                val clickable = inside &&
                    runCatching { node.isClickable && node.isEnabled }.getOrDefault(false)
                if (clickable && current.depth >= bestDepth) {
                    best?.let { recycleCompat(it) }
                    best = node
                    bestDepth = current.depth
                } else {
                    recycleCompat(node)
                }
            }
        } finally {
            while (queue.isNotEmpty()) {
                val leftover = queue.pollFirst()?.node ?: continue
                if (leftover !== best) {
                    recycleCompat(leftover)
                }
            }
        }
        return best
    }

    private fun executeGlobalAction(action: HostGlobalAction) {
        val globalId = when (action) {
            HostGlobalAction.BACK -> GLOBAL_ACTION_BACK
            HostGlobalAction.HOME -> GLOBAL_ACTION_HOME
            HostGlobalAction.RECENTS -> GLOBAL_ACTION_RECENTS
            HostGlobalAction.LOCK_SCREEN -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    GLOBAL_ACTION_LOCK_SCREEN
                } else {
                    return
                }
            }
        }
        runCatching { performGlobalAction(globalId) }
            .onFailure { Log.w(TAG, "performGlobalAction($action) failed: ${it.message}") }
    }

    private fun insertTextIntoFocusedNode(textToInsert: String) {
        if (textToInsert.isEmpty()) return
        withFocusedEditableNode { node ->
            val current = readEditableText(node)
            val (selStart, selEnd) = resolveSelection(node, current.length)
            val updated = buildString(current.length + textToInsert.length) {
                append(current, 0, selStart)
                append(textToInsert)
                append(current, selEnd, current.length)
            }
            val newCursor = selStart + textToInsert.length
            applyNodeText(node, updated, newCursor)
        }
    }

    private fun executeEditAction(action: HostEditAction) {
        withFocusedEditableNode { node ->
            when (action) {
                HostEditAction.ENTER -> {
                    val performedIme = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                    } else {
                        false
                    }
                    if (!performedIme) {
                        val current = readEditableText(node)
                        val (selStart, selEnd) = resolveSelection(node, current.length)
                        val updated = current.substring(0, selStart) + "\n" + current.substring(selEnd)
                        applyNodeText(node, updated, selStart + 1)
                    }
                }
                HostEditAction.BACKSPACE -> {
                    val current = readEditableText(node)
                    val (selStart, selEnd) = resolveSelection(node, current.length)
                    when {
                        selEnd > selStart -> {
                            val updated = current.removeRange(selStart, selEnd)
                            applyNodeText(node, updated, selStart)
                        }
                        selStart > 0 -> {
                            val updated = current.removeRange(selStart - 1, selStart)
                            applyNodeText(node, updated, selStart - 1)
                        }
                    }
                }
                HostEditAction.DELETE -> {
                    val current = readEditableText(node)
                    val (selStart, selEnd) = resolveSelection(node, current.length)
                    when {
                        selEnd > selStart -> {
                            val updated = current.removeRange(selStart, selEnd)
                            applyNodeText(node, updated, selStart)
                        }
                        selStart < current.length -> {
                            val updated = current.removeRange(selStart, selStart + 1)
                            applyNodeText(node, updated, selStart)
                        }
                    }
                }
                HostEditAction.TAB -> {
                    val nextFocus = node.focusSearch(android.view.View.FOCUS_FORWARD)
                    if (nextFocus != null) {
                        runCatching { nextFocus.performAction(AccessibilityNodeInfo.ACTION_FOCUS) }
                        recycleCompat(nextFocus)
                    } else {
                        val current = readEditableText(node)
                        val (selStart, selEnd) = resolveSelection(node, current.length)
                        val updated = current.substring(0, selStart) + "\t" + current.substring(selEnd)
                        applyNodeText(node, updated, selStart + 1)
                    }
                }
                HostEditAction.MOVE_LEFT -> moveCursor(node, -1)
                HostEditAction.MOVE_RIGHT -> moveCursor(node, +1)
                HostEditAction.MOVE_UP -> {
                    val up = node.focusSearch(android.view.View.FOCUS_UP)
                    if (up != null) {
                        runCatching { up.performAction(AccessibilityNodeInfo.ACTION_FOCUS) }
                        recycleCompat(up)
                    }
                }
                HostEditAction.MOVE_DOWN -> {
                    val down = node.focusSearch(android.view.View.FOCUS_DOWN)
                    if (down != null) {
                        runCatching { down.performAction(AccessibilityNodeInfo.ACTION_FOCUS) }
                        recycleCompat(down)
                    }
                }
                HostEditAction.SELECT_ALL -> {
                    val len = readEditableText(node).length
                    setNodeSelection(node, 0, len)
                }
                HostEditAction.COPY -> {
                    runCatching { node.performAction(AccessibilityNodeInfo.ACTION_COPY) }
                }
                HostEditAction.PASTE -> {
                    runCatching { node.performAction(AccessibilityNodeInfo.ACTION_PASTE) }
                }
                HostEditAction.CUT -> {
                    runCatching { node.performAction(AccessibilityNodeInfo.ACTION_CUT) }
                }
            }
        }
    }

    private fun moveCursor(node: AccessibilityNodeInfo, delta: Int) {
        val len = readEditableText(node).length
        val (selStart, selEnd) = resolveSelection(node, len)
        val target = ((if (delta < 0) selStart else selEnd) + delta).coerceIn(0, len)
        setNodeSelection(node, target, target)
    }

    private fun readEditableText(node: AccessibilityNodeInfo): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText) {
            return ""
        }
        return node.text?.toString().orEmpty()
    }

    /**
     * Flutter text fields frequently report a stale or nonsensical selection (-1, or past the
     * end of a just-updated text). Such a cursor cannot be trusted: fall back to the end of the
     * text so remote typing appends instead of landing in the middle.
     */
    private fun resolveSelection(node: AccessibilityNodeInfo, textLength: Int): Pair<Int, Int> {
        val rawStart = node.textSelectionStart
        val rawEnd = node.textSelectionEnd
        if (rawStart < 0 || rawEnd < 0 || rawStart > textLength || rawEnd > textLength) {
            return textLength to textLength
        }
        return if (rawStart <= rawEnd) rawStart to rawEnd else rawEnd to rawStart
    }

    private fun applyNodeText(node: AccessibilityNodeInfo, newText: String, cursorPos: Int) {
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, newText)
        }
        if (node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
            // Put the caret after the inserted text so the next remote keystroke follows it.
            val cursor = cursorPos.coerceIn(0, newText.length)
            setNodeSelection(node, cursor, cursor)
        }
    }

    private fun setNodeSelection(node: AccessibilityNodeInfo, start: Int, end: Int) {
        val args = Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, start)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, end)
        }
        runCatching { node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, args) }
    }

    private inline fun withFocusedEditableNode(block: (AccessibilityNodeInfo) -> Unit) {
        val focused = runCatching { findFocus(AccessibilityNodeInfo.FOCUS_INPUT) }.getOrNull()
            ?: findEditableInRoot()
            ?: return
        try {
            if (focused.isEditable) {
                block(focused)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Focused node edit failed: ${e.message}")
        } finally {
            recycleCompat(focused)
        }
    }

    private class TraversalNode(val node: AccessibilityNodeInfo, val depth: Int)

    /**
     * One queued stroke plus the tap point used for the node-click fallback. Only [Tap]
     * actions carry [tapX]/[tapY]; long press, drag, and scroll stay on the gesture path.
     */
    private data class PendingGesture(
        val description: GestureDescription,
        val tapX: Float? = null,
        val tapY: Float? = null,
        val retried: Boolean = false,
    )

    private fun findEditableInRoot(): AccessibilityNodeInfo? {
        val root = runCatching { rootInActiveWindow }.getOrNull() ?: return null
        val queue = ArrayDeque<TraversalNode>()
        queue.add(TraversalNode(root, depth = 0))
        var match: AccessibilityNodeInfo? = null
        var visited = 0
        try {
            while (queue.isNotEmpty() && visited < MAX_TRAVERSAL_NODES) {
                val current = queue.pollFirst() ?: continue
                val node = current.node
                visited++
                if (node.isEditable && node.isFocused) {
                    match = node
                    break
                }
                if (current.depth < MAX_TRAVERSAL_DEPTH) {
                    val childCount = node.childCount
                    for (i in 0 until childCount) {
                        node.getChild(i)?.let { queue.addLast(TraversalNode(it, current.depth + 1)) }
                    }
                }
                recycleCompat(node)
            }
        } finally {
            while (queue.isNotEmpty()) {
                val leftover = queue.pollFirst()?.node ?: continue
                if (leftover !== match) {
                    recycleCompat(leftover)
                }
            }
        }
        return match
    }

    private fun recycleCompat(node: AccessibilityNodeInfo) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            @Suppress("DEPRECATION")
            runCatching { node.recycle() }
        }
    }

    companion object {
        private const val TAG = "NyaDeskA11yService"
        private const val MAX_PENDING_GESTURES = 8
        private const val MAX_GESTURE_DURATION_MS = 2_000L
        private const val GESTURE_CALLBACK_TIMEOUT_MS = 800L
        private const val MAX_TRAVERSAL_NODES = 500
        private const val MAX_TRAVERSAL_DEPTH = 30

        @Volatile
        var instance: NyaDeskAccessibilityService? = null
            private set

        private val _isConnected = MutableStateFlow(false)
        val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

        /**
         * Returns true if [NyaDeskAccessibilityService] is currently bound, or listed as enabled
         * in system Accessibility settings.
         */
        fun isServiceEnabled(context: Context): Boolean {
            if (instance != null) return true
            val enabled = runCatching {
                Settings.Secure.getString(
                    context.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                )
            }.getOrNull().orEmpty()
            if (enabled.isBlank()) return false
            val expected = ComponentName(context, NyaDeskAccessibilityService::class.java)
            val flattened = expected.flattenToString()
            val shortFlattened = expected.flattenToShortString()
            return enabled.split(':').any { entry ->
                entry.equals(flattened, ignoreCase = true) ||
                    entry.equals(shortFlattened, ignoreCase = true)
            }
        }
    }
}
