package com.nyadesk.android.host

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ComponentName
import android.content.Context
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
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
    private val gestureQueue = ArrayDeque<GestureDescription>()
    private var gestureInFlight = false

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
        gestureQueue.addLast(gesture)
        pumpGestureQueue()
    }

    private fun pumpGestureQueue() {
        if (gestureInFlight) return
        val next = gestureQueue.pollFirst() ?: return
        gestureInFlight = true
        val accepted = runCatching {
            dispatchGesture(
                next,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        gestureInFlight = false
                        pumpGestureQueue()
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        gestureInFlight = false
                        pumpGestureQueue()
                    }
                },
                mainHandler,
            )
        }.getOrDefault(false)

        if (!accepted) {
            gestureInFlight = false
            pumpGestureQueue()
        }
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

    private fun resolveSelection(node: AccessibilityNodeInfo, textLength: Int): Pair<Int, Int> {
        val rawStart = node.textSelectionStart
        val rawEnd = node.textSelectionEnd
        if (rawStart < 0 || rawEnd < 0) {
            return textLength to textLength
        }
        val start = rawStart.coerceIn(0, textLength)
        val end = rawEnd.coerceIn(0, textLength)
        return if (start <= end) start to end else end to start
    }

    private fun applyNodeText(node: AccessibilityNodeInfo, newText: String, cursorPos: Int) {
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, newText)
        }
        if (node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
            setNodeSelection(node, cursorPos, cursorPos)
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
