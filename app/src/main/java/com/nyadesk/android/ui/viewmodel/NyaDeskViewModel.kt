package com.nyadesk.android.ui.viewmodel

import android.content.Context
import android.content.Intent
import androidx.compose.runtime.Immutable
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.nyadesk.android.core.AppContainer
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.DeviceInfo
import com.nyadesk.android.core.HostSessionManager
import com.nyadesk.android.core.HostSessionState
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.ProtocolJson
import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.core.TouchInputMode
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer

private const val DEVICE_ID_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
private const val PREFS_NAME = "nyadesk_ui_prefs"
private const val KEY_RECENT_DEVICES = "recent_devices_v1"
private const val MAX_RECENT_DEVICES = 10

enum class TargetInputKind {
    EMPTY,
    PAIRING_CODE,
    DEVICE_ID,
    INVALID,
}

@Immutable
@Serializable
data class RecentDevice(
    val target: String,
    val label: String = "",
    val lastUsedMs: Long = 0L,
    val lastMode: String = ConnectRequest.MODE_CONTROL,
)

@Immutable
data class SettingsFormState(
    val serverUrl: String = "",
    val stunServersText: String = "",
    val enableRelay: Boolean = true,
    val relayUrl: String = "",
    val allowInsecureHttp: Boolean = false,
    val autoAccept: Boolean = false,
    val allowControl: Boolean = true,
    val fps: Int = 60,
    val bitrateKbps: Int = 8000,
    val resolution: String = "auto",
    val codec: String = "h264",
    val isSaving: Boolean = false,
    val isDirty: Boolean = false,
) {
    companion object {
        fun fromDeviceInfo(info: DeviceInfo): SettingsFormState = SettingsFormState(
            serverUrl = info.serverUrl,
            stunServersText = info.stun.joinToString("\n"),
            enableRelay = info.enableRelay,
            relayUrl = info.relayUrl,
            allowInsecureHttp = info.allowInsecureHttp,
            autoAccept = info.autoAccept,
            allowControl = info.allowControl,
            fps = info.fps.coerceIn(1, 240),
            bitrateKbps = info.bitrateKbps.coerceIn(500, 500_000),
            resolution = info.resolution.ifBlank { "auto" },
            codec = info.codec.ifBlank { "h264" },
            isSaving = false,
            isDirty = false,
        )
    }
}

@Immutable
data class NyaDeskUiState(
    val engineRunning: Boolean = false,
    val serverOnline: Boolean = false,
    val statusError: String? = null,
    val deviceInfo: DeviceInfo = DeviceInfo(),
    val pairingCode: String = "",
    val pairingExpiresAtMs: Long = 0L,
    val pairingRemainingSec: Long = 0L,
    val isRefreshingPairing: Boolean = false,
    val recentDevices: List<RecentDevice> = emptyList(),
    val controllerState: ControllerSessionState = ControllerSessionState(),
    val hostState: HostSessionState = HostSessionState(),
    val isConnecting: Boolean = false,
    val connectTargetInput: String = "",
    val connectPassword: String = "",
    val connectViewOnly: Boolean = false,
    val lastConnectTarget: String = "",
    val lastConnectPassword: String = "",
    val lastConnectViewOnly: Boolean = false,
    val settingsForm: SettingsFormState = SettingsFormState(),
) {
    val targetInputKind: TargetInputKind
        get() = classifyTargetInput(connectTargetInput)

    val normalizedTarget: String
        get() = normalizeTargetInput(connectTargetInput)

    val formattedDeviceId: String
        get() = formatDeviceId(deviceInfo.deviceId)
}

sealed interface UiEffect {
    data class Snackbar(val message: String, val isError: Boolean = false) : UiEffect
    data object RequestMediaProjection : UiEffect
}

fun normalizeTargetInput(raw: String): String =
    raw.filterNot { it.isWhitespace() || it == '-' }.uppercase()

fun classifyTargetInput(raw: String): TargetInputKind {
    val clean = normalizeTargetInput(raw)
    if (clean.isEmpty()) return TargetInputKind.EMPTY
    if (clean.length == 6 && clean.all { it.isDigit() }) return TargetInputKind.PAIRING_CODE
    if (clean.length == 9 && clean.all { it in DEVICE_ID_ALPHABET }) return TargetInputKind.DEVICE_ID
    return TargetInputKind.INVALID
}

fun formatDeviceId(deviceId: String): String {
    val clean = normalizeTargetInput(deviceId)
    return if (clean.length == 9) {
        "${clean.substring(0, 3)} ${clean.substring(3, 6)} ${clean.substring(6, 9)}"
    } else {
        clean.ifBlank { "--- --- ---" }
    }
}

fun formatPairingCode(code: String): String {
    val clean = code.filter { it.isDigit() }
    return if (clean.length == 6) {
        "${clean.substring(0, 3)} ${clean.substring(3, 6)}"
    } else {
        clean
    }
}

fun formatCountdown(seconds: Long): String {
    val clamped = seconds.coerceAtLeast(0L)
    val mins = clamped / 60
    val secs = clamped % 60
    return "%d:%02d".format(mins, secs)
}

class NyaDeskViewModel(
    private val container: AppContainer,
) : ViewModel() {

    val netTransport: NetTransport get() = container.netTransport
    val controllerSessionManager: ControllerSessionManager get() = container.controllerSessionManager
    val hostSessionManager: HostSessionManager get() = container.hostSessionManager

    private val prefs = container.appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private val _uiState = MutableStateFlow(
        NyaDeskUiState(
            engineRunning = netTransport.isRunning.value,
            serverOnline = netTransport.deviceStatus.value.online,
            statusError = netTransport.deviceStatus.value.error,
            recentDevices = loadRecentDevices(),
            controllerState = controllerSessionManager.state.value,
            hostState = hostSessionManager.state.value,
        )
    )
    val uiState: StateFlow<NyaDeskUiState> = _uiState.asStateFlow()

    private val _effects = MutableSharedFlow<UiEffect>(extraBufferCapacity = 16)
    val effects: SharedFlow<UiEffect> = _effects.asSharedFlow()

    init {
        observeEngineLifecycle()
        observeSessionManagers()
        observeProtocolEvents()
        startPairingCountdownTicker()
        refreshDeviceInfo(silent = true)
    }

    private fun observeEngineLifecycle() {
        viewModelScope.launch {
            netTransport.isRunning.collect { running ->
                _uiState.update { it.copy(engineRunning = running) }
                if (running) {
                    refreshDeviceInfo(silent = true)
                }
            }
        }
        viewModelScope.launch {
            netTransport.deviceStatus.collect { status ->
                val wasOffline = !_uiState.value.serverOnline
                _uiState.update {
                    it.copy(
                        serverOnline = status.online,
                        statusError = status.error,
                    )
                }
                if (status.online && wasOffline) {
                    refreshDeviceInfo(silent = true)
                }
            }
        }
        viewModelScope.launch {
            netTransport.pairingUpdates.collect { pairing ->
                applyPairingInfo(pairing.code, pairing.expiresAt)
            }
        }
    }

    private fun observeSessionManagers() {
        viewModelScope.launch {
            controllerSessionManager.state.collect { ctrlState ->
                _uiState.update { current ->
                    current.copy(
                        controllerState = ctrlState,
                        isConnecting = ctrlState.connectionState == "connecting" ||
                            ctrlState.connectionState == "authorizing",
                    )
                }
            }
        }
        viewModelScope.launch {
            hostSessionManager.state.collect { hState ->
                val prevError = _uiState.value.hostState.lastError
                _uiState.update { it.copy(hostState = hState) }
                if (!hState.lastError.isNullOrBlank() && hState.lastError != prevError) {
                    emitSnackbar(hState.lastError, isError = true)
                }
            }
        }
    }

    private fun observeProtocolEvents() {
        viewModelScope.launch {
            netTransport.events.collect { event ->
                if (event is NetEvent.Error) {
                    val msg = buildString {
                        if (event.error.code.isNotBlank()) {
                            append('[')
                            append(event.error.code)
                            append("] ")
                        }
                        append(event.error.message.ifBlank { "Network error" })
                    }
                    emitSnackbar(msg, isError = true)
                }
            }
        }
    }

    private fun startPairingCountdownTicker() {
        viewModelScope.launch {
            while (isActive) {
                val expiresAt = _uiState.value.pairingExpiresAtMs
                if (expiresAt > 0L) {
                    val remaining = ((expiresAt - System.currentTimeMillis()) / 1000L).coerceAtLeast(0L)
                    if (remaining != _uiState.value.pairingRemainingSec) {
                        _uiState.update { it.copy(pairingRemainingSec = remaining) }
                    }
                } else if (_uiState.value.pairingRemainingSec != 0L) {
                    _uiState.update { it.copy(pairingRemainingSec = 0L) }
                }
                delay(1000L)
            }
        }
    }

    fun refreshDeviceInfo(silent: Boolean = false) {
        viewModelScope.launch {
            netTransport.deviceInfo()
                .onSuccess { info ->
                    val remaining = if (info.pairingExpiresAt > 0L) {
                        ((info.pairingExpiresAt - System.currentTimeMillis()) / 1000L).coerceAtLeast(0L)
                    } else {
                        0L
                    }
                    _uiState.update { state ->
                        val nextForm = if (state.settingsForm.isDirty) {
                            state.settingsForm
                        } else {
                            SettingsFormState.fromDeviceInfo(info)
                        }
                        state.copy(
                            deviceInfo = info,
                            serverOnline = info.serverConnected || state.serverOnline,
                            pairingCode = info.pairingCode.ifBlank { state.pairingCode },
                            pairingExpiresAtMs = if (info.pairingExpiresAt > 0L) info.pairingExpiresAt else state.pairingExpiresAtMs,
                            pairingRemainingSec = if (info.pairingExpiresAt > 0L) remaining else state.pairingRemainingSec,
                            settingsForm = nextForm,
                        )
                    }
                }
                .onFailure { err ->
                    if (!silent) {
                        emitSnackbar("Failed to load device info: ${err.message}", isError = true)
                    }
                }
        }
    }

    fun onTargetInputChanged(value: String) {
        // Keep formatting forgiving while preventing runaway input
        val filtered = value.filter { it.isLetterOrDigit() || it.isWhitespace() || it == '-' }.take(15)
        _uiState.update { it.copy(connectTargetInput = filtered) }
    }

    fun onPasswordChanged(value: String) {
        _uiState.update { it.copy(connectPassword = value) }
    }

    fun onViewOnlyChanged(viewOnly: Boolean) {
        _uiState.update { it.copy(connectViewOnly = viewOnly) }
    }

    fun selectRecentDevice(recent: RecentDevice) {
        _uiState.update {
            it.copy(
                connectTargetInput = recent.target,
                connectViewOnly = recent.lastMode == ConnectRequest.MODE_VIEW,
            )
        }
    }

    fun connectRemote(
        targetOverride: String? = null,
        passwordOverride: String? = null,
        viewOnlyOverride: Boolean? = null,
    ) {
        val snapshot = _uiState.value
        val rawTarget = targetOverride ?: snapshot.connectTargetInput
        val password = (passwordOverride ?: snapshot.connectPassword).trim().ifBlank { null }
        val viewOnly = viewOnlyOverride ?: snapshot.connectViewOnly
        val mode = if (viewOnly) ConnectRequest.MODE_VIEW else ConnectRequest.MODE_CONTROL
        val cleanTarget = normalizeTargetInput(rawTarget)

        when (classifyTargetInput(cleanTarget)) {
            TargetInputKind.EMPTY -> {
                emitSnackbar("Enter a 9-char Device ID or 6-digit Pairing Code", isError = true)
                return
            }
            TargetInputKind.INVALID -> {
                emitSnackbar("Must be a 9-char Device ID or 6-digit Pairing Code", isError = true)
                return
            }
            TargetInputKind.PAIRING_CODE, TargetInputKind.DEVICE_ID -> Unit
        }

        _uiState.update {
            it.copy(
                isConnecting = true,
                lastConnectTarget = cleanTarget,
                lastConnectPassword = password.orEmpty(),
                lastConnectViewOnly = viewOnly,
            )
        }

        viewModelScope.launch {
            val result = when (classifyTargetInput(cleanTarget)) {
                TargetInputKind.PAIRING_CODE -> {
                    controllerSessionManager.connectByPairingCode(
                        code = cleanTarget,
                        password = password,
                        mode = mode,
                    )
                }
                else -> {
                    controllerSessionManager.connect(
                        request = ConnectRequest(
                            deviceId = cleanTarget,
                            password = password,
                            mode = mode,
                        ),
                        peerLabel = formatDeviceId(cleanTarget),
                    )
                }
            }

            result.onSuccess {
                saveRecentDevice(
                    RecentDevice(
                        target = cleanTarget,
                        label = if (cleanTarget.length == 9) formatDeviceId(cleanTarget) else "Pairing $cleanTarget",
                        lastUsedMs = System.currentTimeMillis(),
                        lastMode = mode,
                    )
                )
            }.onFailure { err ->
                _uiState.update { it.copy(isConnecting = false) }
                emitSnackbar("Connection failed: ${err.message ?: "Unknown error"}", isError = true)
            }
        }
    }

    fun retryLastConnection() {
        val state = _uiState.value
        val target = state.lastConnectTarget.ifBlank { state.controllerState.peerDeviceId }
        if (target.isBlank()) {
            emitSnackbar("No previous target to reconnect", isError = true)
            return
        }
        connectRemote(
            targetOverride = target,
            passwordOverride = state.lastConnectPassword,
            viewOnlyOverride = state.lastConnectViewOnly,
        )
    }

    fun disconnectController() {
        viewModelScope.launch {
            controllerSessionManager.disconnect()
            _uiState.update { it.copy(isConnecting = false) }
        }
    }

    fun removeRecentDevice(target: String) {
        val updated = _uiState.value.recentDevices.filterNot { it.target.equals(target, ignoreCase = true) }
        persistRecentDevices(updated)
        _uiState.update { it.copy(recentDevices = updated) }
    }

    fun clearRecentDevices() {
        persistRecentDevices(emptyList())
        _uiState.update { it.copy(recentDevices = emptyList()) }
        emitSnackbar("Recent devices cleared")
    }

    // --- Host Mode Actions ---

    fun setHostModeEnabled(enable: Boolean) {
        if (enable) {
            if (_uiState.value.hostState.mediaProjectionGranted) {
                refreshPairingCode(silent = true)
            } else {
                _effects.tryEmit(UiEffect.RequestMediaProjection)
            }
        } else {
            hostSessionManager.disableHost()
            emitSnackbar("Remote host mode disabled")
        }
    }

    fun requestMediaProjectionPermission() {
        _effects.tryEmit(UiEffect.RequestMediaProjection)
    }

    fun onMediaProjectionResult(resultCode: Int, data: Intent) {
        hostSessionManager.onMediaProjectionResult(resultCode, data)
        if (_uiState.value.pairingCode.isBlank() || _uiState.value.pairingRemainingSec <= 0L) {
            refreshPairingCode(silent = true)
        }
        emitSnackbar("Screen capture enabled for remote host")
    }

    fun onMediaProjectionDenied() {
        emitSnackbar("Screen capture permission is required to allow remote control", isError = true)
    }

    fun updateAccessibilityStatus(enabled: Boolean) {
        hostSessionManager.updateAccessibilityStatus(enabled)
    }

    fun refreshPairingCode(silent: Boolean = false) {
        viewModelScope.launch {
            _uiState.update { it.copy(isRefreshingPairing = true) }
            netTransport.createPairing()
                .onSuccess { pairing ->
                    applyPairingInfo(pairing.code, pairing.expiresAt)
                    if (!silent) {
                        emitSnackbar("Pairing code refreshed")
                    }
                }
                .onFailure { err ->
                    if (!silent) {
                        emitSnackbar("Failed to refresh pairing code: ${err.message}", isError = true)
                    }
                }
            _uiState.update { it.copy(isRefreshingPairing = false) }
        }
    }

    private fun applyPairingInfo(code: String, expiresAt: Long) {
        val remaining = if (expiresAt > 0L) {
            ((expiresAt - System.currentTimeMillis()) / 1000L).coerceAtLeast(0L)
        } else {
            0L
        }
        _uiState.update {
            it.copy(
                pairingCode = code,
                pairingExpiresAtMs = expiresAt,
                pairingRemainingSec = remaining,
            )
        }
    }

    fun approveIncomingSession(sessionId: String, allowControl: Boolean) {
        viewModelScope.launch {
            hostSessionManager.approveIncoming(sessionId, allowControl)
                .onSuccess {
                    emitSnackbar(
                        if (allowControl) "Session approved with full control"
                        else "Session approved (view only)"
                    )
                }
                .onFailure { err ->
                    emitSnackbar("Failed to approve session: ${err.message}", isError = true)
                }
        }
    }

    fun rejectIncomingSession(sessionId: String, reason: String = "Rejected by user") {
        viewModelScope.launch {
            hostSessionManager.rejectIncoming(sessionId, reason)
                .onFailure { err ->
                    emitSnackbar("Failed to reject session: ${err.message}", isError = true)
                }
        }
    }

    fun kickHostViewer(sessionId: String) {
        viewModelScope.launch {
            hostSessionManager.kickSession(sessionId)
                .onSuccess { emitSnackbar("Remote viewer disconnected") }
                .onFailure { err -> emitSnackbar("Failed to disconnect viewer: ${err.message}", isError = true) }
        }
    }

    // --- Remote Session Controller Actions ---

    fun setTouchMode(mode: TouchInputMode) {
        controllerSessionManager.setTouchMode(mode)
    }

    fun sendKeyTap(hidCode: Int) {
        controllerSessionManager.sendInput(InputEvent.Key(code = hidCode, down = true))
        controllerSessionManager.sendInput(InputEvent.Key(code = hidCode, down = false))
    }

    fun sendKeyEvent(hidCode: Int, down: Boolean) {
        controllerSessionManager.sendInput(InputEvent.Key(code = hidCode, down = down))
    }

    fun sendKeyCombo(hidCodes: List<Int>) {
        controllerSessionManager.sendKeyCombo(hidCodes)
    }

    fun sendText(text: String) {
        if (text.isNotEmpty()) {
            controllerSessionManager.sendText(text)
        }
    }

    fun releaseAllInputs() {
        controllerSessionManager.releaseAllInputs()
    }

    fun requestForceIdr() {
        viewModelScope.launch {
            controllerSessionManager.requestForceIdr()
            emitSnackbar("Requested video keyframe (IDR)")
        }
    }

    fun requestQuality(
        resolution: String? = null,
        codec: String? = null,
        fps: Int? = null,
        bitrateKbps: Int? = null,
    ) {
        viewModelScope.launch {
            controllerSessionManager.requestQuality(
                resolution = resolution,
                codec = codec,
                fps = fps,
                bitrateKbps = bitrateKbps,
            )
            val summary = buildList {
                resolution?.let { add(it.uppercase()) }
                codec?.let { add(if (it.equals("hevc", true)) "H.265" else "H.264") }
                fps?.let { add("${it}fps") }
                bitrateKbps?.let { add("${it / 1000}Mbps") }
            }.joinToString(" · ")
            emitSnackbar("Quality updated${if (summary.isNotEmpty()) ": $summary" else ""}")
        }
    }

    // --- Settings Actions ---

    fun updateSettingsForm(transform: (SettingsFormState) -> SettingsFormState) {
        _uiState.update { state ->
            state.copy(settingsForm = transform(state.settingsForm).copy(isDirty = true))
        }
    }

    fun resetSettingsForm() {
        _uiState.update { state ->
            state.copy(settingsForm = SettingsFormState.fromDeviceInfo(state.deviceInfo))
        }
    }

    fun saveSettings() {
        val form = _uiState.value.settingsForm
        val serverUrl = form.serverUrl.trim()
        val relayUrl = form.relayUrl.trim()
        val stunList = form.stunServersText
            .lineSequence()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .toList()

        if (serverUrl.isNotEmpty() &&
            !serverUrl.startsWith("https://", ignoreCase = true) &&
            !serverUrl.startsWith("http://", ignoreCase = true)
        ) {
            emitSnackbar("Signaling URL must start with https:// or http://", isError = true)
            return
        }

        val clampedFps = form.fps.coerceIn(1, 240)
        val clampedBitrate = form.bitrateKbps.coerceIn(500, 500_000)

        viewModelScope.launch {
            _uiState.update { it.copy(settingsForm = it.settingsForm.copy(isSaving = true)) }

            val update = SettingsUpdate(
                serverUrl = serverUrl.ifEmpty { null },
                stun = stunList,
                autoAccept = form.autoAccept,
                allowControl = form.allowControl,
                fps = clampedFps,
                bitrateKbps = clampedBitrate,
                resolution = form.resolution,
                codec = form.codec,
                allowInsecureHttp = form.allowInsecureHttp,
                enableRelay = form.enableRelay,
                relayUrl = relayUrl,
            )

            netTransport.updateSettings(update)
                .onSuccess {
                    _uiState.update { state ->
                        state.copy(
                            settingsForm = state.settingsForm.copy(
                                isSaving = false,
                                isDirty = false,
                            )
                        )
                    }
                    emitSnackbar("Settings saved")
                    refreshDeviceInfo(silent = true)
                }
                .onFailure { err ->
                    _uiState.update { state ->
                        state.copy(settingsForm = state.settingsForm.copy(isSaving = false))
                    }
                    emitSnackbar("Failed to save settings: ${err.message}", isError = true)
                }
        }
    }

    fun notifyCopied(label: String) {
        emitSnackbar("$label copied to clipboard")
    }

    private fun emitSnackbar(message: String, isError: Boolean = false) {
        _effects.tryEmit(UiEffect.Snackbar(message = message, isError = isError))
    }

    private fun saveRecentDevice(entry: RecentDevice) {
        val current = _uiState.value.recentDevices
        val updated = buildList {
            add(entry)
            current.forEach { existing ->
                if (!existing.target.equals(entry.target, ignoreCase = true)) {
                    add(existing)
                }
            }
        }.take(MAX_RECENT_DEVICES)
        persistRecentDevices(updated)
        _uiState.update { it.copy(recentDevices = updated) }
    }

    private fun loadRecentDevices(): List<RecentDevice> {
        val raw = prefs.getString(KEY_RECENT_DEVICES, null).orEmpty()
        if (raw.isBlank()) return emptyList()
        return runCatching {
            ProtocolJson.decodeFromString(ListSerializer(RecentDevice.serializer()), raw)
        }.getOrDefault(emptyList())
    }

    private fun persistRecentDevices(items: List<RecentDevice>) {
        runCatching {
            val encoded = ProtocolJson.encodeToString(ListSerializer(RecentDevice.serializer()), items)
            prefs.edit().putString(KEY_RECENT_DEVICES, encoded).apply()
        }
    }

    companion object {
        fun factory(container: AppContainer): ViewModelProvider.Factory =
            object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T {
                    if (modelClass.isAssignableFrom(NyaDeskViewModel::class.java)) {
                        return NyaDeskViewModel(container) as T
                    }
                    throw IllegalArgumentException("Unknown ViewModel class: ${modelClass.name}")
                }
            }
    }
}
