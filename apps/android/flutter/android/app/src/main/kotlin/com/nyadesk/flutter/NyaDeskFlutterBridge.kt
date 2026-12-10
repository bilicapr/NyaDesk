package com.nyadesk.flutter

import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Intent
import android.view.accessibility.AccessibilityManager
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.core.AppContainer
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.data.AppearancePreferences
import com.nyadesk.android.domain.appearance.ThemeMode
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.classifyTargetInput
import com.nyadesk.android.host.NyaDeskAccessibilityService
import com.nyadesk.android.ui.viewmodel.NyaDeskViewModel
import com.nyadesk.android.ui.viewmodel.UiEffect
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Allowlisted Flutter entry points; transport, native input, and history policies stay in app/. */
internal class NyaDeskFlutterBridge(
    private val activity: MainActivity,
    container: AppContainer,
    engine: FlutterEngine,
    private val remoteViews: RemoteSurfaceViewFactory,
) : EventChannel.StreamHandler {
    private val vm = ViewModelProvider(activity, NyaDeskViewModel.factory(container))[NyaDeskViewModel::class.java]
    private val controller get() = vm.controllerSessionManager
    private val appearance = AppearancePreferences(activity.applicationContext)
    private val messenger = engine.dartExecutor.binaryMessenger
    private val methods = MethodChannel(messenger, "nyadesk/native")
    private val states = EventChannel(messenger, "nyadesk/state")
    private var sink: EventChannel.EventSink? = null
    private var collecting: Job? = null

    init {
        methods.setMethodCallHandler(::handle)
        states.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        onCancel(null)
        sink = events
        sendState()
        collecting = activity.lifecycleScope.launch {
            activity.repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch { vm.uiState.collect { sendState() } }
                launch {
                    vm.effects.collect { effect ->
                        when (effect) {
                            UiEffect.RequestMediaProjection -> activity.requestScreenCapture()
                            is UiEffect.Snackbar -> sink?.success(mapOf(
                                "type" to "notice", "message" to effect.message, "error" to effect.isError,
                            ))
                        }
                    }
                }
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        collecting?.cancel()
        collecting = null
    }

    private fun snapshot() = encodeState(vm.uiState.value, activity, BuildConfig.VERSION_NAME, appearance.mode.value)

    fun sendState() { sink?.success(mapOf("type" to "state", "state" to snapshot())) }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "getState" -> { result.success(snapshot()); return }
                "connect" -> {
                    val target = call.required<String>("target")
                    require(classifyTargetInput(target) in setOf(TargetInputKind.DEVICE_ID, TargetInputKind.PAIRING_CODE))
                    if (!vm.uiState.value.isConnecting && !vm.controllerSessionManager.state.value.isActive) {
                        vm.connectRemote(target, call.required<String>("password"), call.required<Boolean>("viewOnly"))
                    }
                }
                "retry" -> if (!vm.uiState.value.isConnecting && !vm.controllerSessionManager.state.value.isActive) vm.retryLastConnection()
                "disconnect" -> vm.disconnectController()
                "refreshStatus" -> vm.refreshDeviceInfo()
                "refreshPairing" -> vm.refreshPairingCode()
                "addFavorite" -> vm.addFavorite(call.required("target"), call.required("alias"))
                "toggleFavorite" -> vm.toggleFavorite(call.required("target"))
                "removeRecent" -> vm.removeRecentDevice(call.required("target"))
                "clearRecents" -> vm.clearRecentDevices()
                "hostMode" -> vm.setHostModeEnabled(call.required("enabled"))
                "openAccessibility" -> activity.openAccessibilitySettings()
                "approve" -> vm.approveIncomingSession(call.required("sessionId"), call.required("control"))
                "reject" -> vm.rejectIncomingSession(call.required("sessionId"))
                "kickViewer" -> vm.kickHostViewer(call.required("sessionId"))
                "touchMode" -> sessionFor(call, control = true)?.let { sessionId ->
                    val mode = when (call.required<String>("value")) {
                        "trackpad" -> TouchInputMode.TOUCHPAD
                        "direct" -> TouchInputMode.DIRECT_TOUCH
                        else -> throw IllegalArgumentException("Invalid touch mode")
                    }
                    controller.setTouchMode(mode, sessionId)
                }
                "resetZoom" -> sessionFor(call)?.let(remoteViews::resetZoom)
                "keyboard" -> sessionFor(call, control = true)?.let { sessionId ->
                    controller.sendText(call.required<String>("text").take(500), sessionId)
                }
                "keyTap" -> sessionFor(call, control = true)?.let { sessionId ->
                    val code = call.required<Int>("code")
                    require(code in 4..231)
                    controller.sendKeyCombo(listOf(code), sessionId)
                }
                "keyCombo" -> sessionFor(call, control = true)?.let { sessionId ->
                    val keys = call.required<List<*>>("codes")
                    require(keys.size in 1..6 && keys.all { it is Int && it in 4..231 })
                    controller.sendKeyCombo(keys.filterIsInstance<Int>(), sessionId)
                }
                "mouseClick" -> {
                    val sessionId = call.required<String>("sessionId")
                    val button = call.required<Int>("button")
                    require(button in InputEvent.BUTTON_LEFT..InputEvent.BUTTON_MIDDLE)
                    result.success(remoteViews.clickMouse(sessionId, button))
                    return
                }
                "mouseScroll" -> {
                    val sessionId = call.required<String>("sessionId")
                    val direction = call.required<Int>("direction")
                    require(direction == -1 || direction == 1)
                    result.success(remoteViews.scrollMouse(sessionId, direction))
                    return
                }
                "releaseInputs" -> releaseInputs(call.argument("sessionId"))
                "forceIdr" -> {
                    val sessionId = sessionFor(call, control = true)
                    if (sessionId == null) {
                        result.error("PERMISSION_DENIED", "View-only session cannot send control messages", null)
                        return
                    }
                    vm.requestForceIdr(sessionId)
                }
                "quality" -> {
                    val sessionId = sessionFor(call, control = true)
                    if (sessionId == null) {
                        result.error("PERMISSION_DENIED", "View-only session cannot send control messages", null)
                        return
                    }
                    vm.requestQuality(
                        call.argument("resolution"), call.argument("codec"),
                        call.argument("fps"), call.argument("bitrateKbps"),
                        expectedSessionId = sessionId,
                    )
                }
                "updateSetting" -> vm.updateSettingsForm { applySetting(it, call.required("key"), call.required("value")) }
                "theme" -> {
                    val mode = call.required<String>("value").uppercase(java.util.Locale.ROOT)
                    appearance.select(ThemeMode.valueOf(mode))
                    sendState()
                }
                "language" -> { AppLanguage.select(activity, call.required("value")); sendState() }
                else -> { result.notImplemented(); return }
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("ANDROID_ACTION", error.message, null)
        }
    }

    private fun sessionFor(call: MethodCall, control: Boolean = false): String? {
        val state = controller.state.value
        val expectedSessionId = call.argument<String>("sessionId")
        val allowed = if (control) state.canControl else state.canView
        return state.sessionId?.takeIf { allowed && (expectedSessionId == null || expectedSessionId == it) }
    }

    fun captureGranted(code: Int, data: Intent) = vm.onMediaProjectionResult(code, data)
    fun captureDenied() = vm.onMediaProjectionDenied()
    fun releaseInputs(sessionId: String? = null) {
        remoteViews.releaseInputs(sessionId)
        controller.releaseAllInputs(sessionId)
    }

    fun resume() {
        val manager = activity.getSystemService(AccessibilityManager::class.java)
        val enabled = manager.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).any {
            val service = it.resolveInfo.serviceInfo
            service.packageName == activity.packageName && service.name == NyaDeskAccessibilityService::class.java.name
        }
        vm.updateAccessibilityStatus(enabled)
        vm.refreshDeviceInfo(silent = true)
        sendState()
    }

    fun close() {
        releaseInputs()
        onCancel(null)
        methods.setMethodCallHandler(null)
        states.setStreamHandler(null)
    }
}

private inline fun <reified T> MethodCall.required(key: String): T =
    requireNotNull((arguments as? Map<*, *>)?.get(key) as? T) { "Invalid argument: $key" }
