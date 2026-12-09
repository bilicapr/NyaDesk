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
                "touchMode" -> vm.setTouchMode(if (call.required<String>("value") == "trackpad") TouchInputMode.TOUCHPAD else TouchInputMode.DIRECT_TOUCH)
                "resetZoom" -> remoteViews.resetZoom()
                "keyboard" -> if (canControl()) vm.sendText(call.required<String>("text").take(500))
                "keyTap" -> if (canControl()) vm.sendKeyTap(call.required<Int>("code").also { require(it in 4..231) })
                "keyCombo" -> if (canControl()) {
                    val keys = call.required<List<*>>("codes")
                    require(keys.size in 1..6 && keys.all { it is Int && it in 4..231 })
                    vm.sendKeyCombo(keys.filterIsInstance<Int>())
                }
                "releaseInputs" -> releaseInputs()
                "forceIdr" -> vm.requestForceIdr()
                "quality" -> vm.requestQuality(call.argument("resolution"), call.argument("codec"), call.argument("fps"), call.argument("bitrateKbps"))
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

    private fun canControl() = vm.controllerSessionManager.state.value.let {
        it.isConnected && it.permission.view && it.permission.control
    }

    fun captureGranted(code: Int, data: Intent) = vm.onMediaProjectionResult(code, data)
    fun captureDenied() = vm.onMediaProjectionDenied()
    fun releaseInputs() = vm.releaseAllInputs()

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
