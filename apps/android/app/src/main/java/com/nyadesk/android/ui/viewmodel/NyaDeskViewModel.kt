package com.nyadesk.android.ui.viewmodel

import android.content.Intent
import androidx.annotation.StringRes
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.R
import com.nyadesk.android.controller.ControllerForegroundService
import com.nyadesk.android.core.AppContainer
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.HostSessionManager
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.data.devices.DeviceHistoryStore
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.addFavoriteDevice
import com.nyadesk.android.domain.devices.classifyTargetInput
import com.nyadesk.android.domain.devices.formatDeviceId
import com.nyadesk.android.domain.devices.orderRecentDevices
import com.nyadesk.android.domain.devices.parseTargetInput
import com.nyadesk.android.domain.devices.sameTarget
import com.nyadesk.android.domain.devices.upsertRecentDevice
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

class NyaDeskViewModel(
    private val container: AppContainer,
) : ViewModel() {

    val netTransport: NetTransport get() = container.netTransport
    val controllerSessionManager: ControllerSessionManager get() = container.controllerSessionManager
    val hostSessionManager: HostSessionManager get() = container.hostSessionManager

    private fun text(@StringRes id: Int, vararg args: Any): String =
        AppLanguage.contextFor(container.appContext).getString(id, *args)

    private val deviceHistory = DeviceHistoryStore(container.appContext)

    private val _uiState = MutableStateFlow(
        NyaDeskUiState(
            engineRunning = netTransport.isRunning.value,
            serverOnline = netTransport.deviceStatus.value.online,
            statusError = netTransport.deviceStatus.value.error,
            recentDevices = deviceHistory.load(),
            controllerState = controllerSessionManager.state.value,
            hostState = hostSessionManager.state.value,
        )
    )
    val uiState: StateFlow<NyaDeskUiState> = _uiState.asStateFlow()

    private val _effects = MutableSharedFlow<UiEffect>(extraBufferCapacity = 16)
    val effects: SharedFlow<UiEffect> = _effects.asSharedFlow()

    // Pairing events can invalidate an in-flight device.info snapshot.
    private var pairingRevision = 0L
    private var deviceInfoRequest = 0L

    private val settings = LiveSettingsEditor(
        scope = viewModelScope,
        write = netTransport::updateSettings,
        onApplied = { if (it.pairingMode != null) refreshDeviceInfo(silent = true) },
        render = { form -> _uiState.update { it.copy(settingsForm = form) } },
        reportFailure = { error -> emitSnackbar(text(R.string.settings_failed, error.message ?: text(R.string.unknown_error)), isError = true) },
    )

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
                pairingRevision++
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
                        append(event.error.message.ifBlank { text(R.string.network_error) })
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
            val request = ++deviceInfoRequest
            val revision = settings.revision
            val pairingReadRevision = pairingRevision
            netTransport.deviceInfo()
                .onSuccess { info ->
                    if (request != deviceInfoRequest) return@onSuccess
                    settings.sync(revision, SettingsFormState.fromDeviceInfo(info))
                    if (pairingRevision == pairingReadRevision) {
                        applyPairingInfo(info.pairingCode, info.pairingExpiresAt)
                    }
                    _uiState.update { it.copy(deviceInfo = info) }
                }
                .onFailure { err ->
                    if (!silent && request == deviceInfoRequest) {
                        emitSnackbar(text(R.string.load_info_failed, err.message ?: text(R.string.unknown_error)), isError = true)
                    }
                }
        }
    }

    fun onTargetInputChanged(value: String) {
        // Don't silently strip or change characters in a case-sensitive secret.
        _uiState.update { it.copy(connectTargetInput = value.take(64)) }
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
                connectPassword = "",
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
        val target = parseTargetInput(rawTarget)
        if (target == null) {
            emitSnackbar(text(if (rawTarget.isBlank()) R.string.enter_target else R.string.invalid_target), isError = true)
            return
        }

        // Start the keep-alive service before the handshake: the transport and decoder
        // must survive the Activity going to the background. It stops itself when the
        // session reaches a terminal state.
        ControllerForegroundService.start(container.appContext)

        _uiState.update {
            it.copy(
                isConnecting = true,
                lastConnectTarget = target.value,
                lastConnectPassword = password.orEmpty(),
                lastConnectViewOnly = viewOnly,
            )
        }

        viewModelScope.launch {
            val result = when (target.kind) {
                TargetInputKind.PAIRING_CODE -> {
                    controllerSessionManager.connectByPairingCode(
                        code = target.value,
                        password = password,
                        mode = mode,
                    )
                }
                else -> {
                    controllerSessionManager.connect(
                        request = ConnectRequest(
                            deviceId = target.value,
                            password = password,
                            mode = mode,
                        ),
                        peerLabel = formatDeviceId(target.value),
                    )
                }
            }

            result.onSuccess {
                // A custom pairing code can be reused. Persist only the resolved device ID, never the secret.
                val peer = parseTargetInput(controllerSessionManager.state.value.peerDeviceId)
                if (peer?.kind == TargetInputKind.DEVICE_ID) {
                    saveRecentDevice(
                        RecentDevice(
                            target = peer.value,
                            label = formatDeviceId(peer.value),
                            lastUsedMs = System.currentTimeMillis(),
                            lastMode = mode,
                        )
                    )
                }
            }.onFailure { err ->
                ControllerForegroundService.stop(container.appContext)
                _uiState.update { it.copy(isConnecting = false) }
                emitSnackbar(text(R.string.connect_failed, err.message ?: text(R.string.unknown_error)), isError = true)
            }
        }
    }

    fun retryLastConnection() {
        val state = _uiState.value
        val target = state.lastConnectTarget.ifBlank { state.controllerState.peerDeviceId }
        if (target.isBlank()) {
            emitSnackbar(text(R.string.no_recent_target), isError = true)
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
            ControllerForegroundService.stop(container.appContext)
            _uiState.update { it.copy(isConnecting = false) }
        }
    }

    fun removeRecentDevice(target: String) {
        val updated = _uiState.value.recentDevices.filterNot { sameTarget(it.target, target) }
        setRecentDevices(updated)
    }

    fun clearRecentDevices() {
        setRecentDevices(_uiState.value.recentDevices.filter { it.favorite }.map { it.copy(lastUsedMs = 0) })
        emitSnackbar(text(R.string.recents_cleared))
    }

    // --- Host Mode Actions ---

    fun setHostModeEnabled(enable: Boolean) {
        if (enable) {
            if (_uiState.value.hostState.mediaProjectionGranted) {
                if (_uiState.value.activePairingCode == null) refreshPairingCode(silent = true)
            } else {
                _effects.tryEmit(UiEffect.RequestMediaProjection)
            }
        } else {
            hostSessionManager.disableHost()
            emitSnackbar(text(R.string.host_disabled))
        }
    }

    fun requestMediaProjectionPermission() {
        _effects.tryEmit(UiEffect.RequestMediaProjection)
    }

    fun onMediaProjectionResult(resultCode: Int, data: Intent) {
        hostSessionManager.onMediaProjectionResult(resultCode, data)
        if (_uiState.value.activePairingCode == null) {
            refreshPairingCode(silent = true)
        }
        emitSnackbar(text(R.string.capture_enabled))
    }

    fun onMediaProjectionDenied() {
        emitSnackbar(text(R.string.capture_denied), isError = true)
    }

    fun updateAccessibilityStatus(enabled: Boolean) {
        hostSessionManager.updateAccessibilityStatus(enabled)
    }

    fun refreshPairingCode(silent: Boolean = false) {
        viewModelScope.launch {
            if (_uiState.value.isRefreshingPairing) return@launch
            _uiState.update { it.copy(isRefreshingPairing = true) }
            netTransport.createPairing()
                .onSuccess {
                    // Use pairing.updated (or a fresh snapshot), not a response that may predate a change of mode.
                    refreshDeviceInfo(silent = true)
                    if (!silent) {
                        emitSnackbar(text(R.string.code_refreshed))
                    }
                }
                .onFailure { err ->
                    if (!silent) {
                        emitSnackbar(text(R.string.code_refresh_failed, err.message ?: text(R.string.unknown_error)), isError = true)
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
                        if (allowControl) text(R.string.approved_control)
                        else text(R.string.approved_view)
                    )
                }
                .onFailure { err ->
                    emitSnackbar(text(R.string.approve_failed, err.message ?: text(R.string.unknown_error)), isError = true)
                }
        }
    }

    fun rejectIncomingSession(sessionId: String, reason: String = "Rejected by user") {
        viewModelScope.launch {
            hostSessionManager.rejectIncoming(sessionId, reason)
                .onFailure { err ->
                    emitSnackbar(text(R.string.reject_failed, err.message ?: text(R.string.unknown_error)), isError = true)
                }
        }
    }

    fun kickHostViewer(sessionId: String) {
        viewModelScope.launch {
            hostSessionManager.kickSession(sessionId)
                .onSuccess { emitSnackbar(text(R.string.viewer_disconnected)) }
                .onFailure { err -> emitSnackbar(text(R.string.kick_failed, err.message ?: text(R.string.unknown_error)), isError = true) }
        }
    }

    // --- Remote Session Controller Actions ---

    fun setTouchMode(mode: TouchInputMode) {
        controllerSessionManager.setTouchMode(mode)
    }

    fun setClipboardSync(enabled: Boolean) {
        controllerSessionManager.setClipboardSync(enabled)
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

    fun requestForceIdr(expectedSessionId: String? = null) {
        viewModelScope.launch {
            if (expectedSessionId != null && controllerSessionManager.state.value.sessionId != expectedSessionId) return@launch
            val result = controllerSessionManager.requestForceIdr(expectedSessionId)
            if (result.isSuccess) {
                emitSnackbar(text(R.string.idr_requested))
            } else {
                emitSnackbar(text(R.string.control_denied), isError = true)
            }
        }
    }

    fun requestQuality(
        resolution: String? = null,
        codec: String? = null,
        fps: Int? = null,
        bitrateKbps: Int? = null,
        expectedSessionId: String? = null,
    ) {
        viewModelScope.launch {
            if (expectedSessionId != null && controllerSessionManager.state.value.sessionId != expectedSessionId) return@launch
            val result = controllerSessionManager.requestQuality(
                resolution = resolution,
                codec = codec,
                fps = fps,
                bitrateKbps = bitrateKbps,
                expectedSessionId = expectedSessionId,
            )
            if (result.isFailure) {
                emitSnackbar(text(R.string.control_denied), isError = true)
                return@launch
            }
            val summary = buildList {
                resolution?.let {
                    add(when (it) {
                        "auto" -> text(R.string.auto)
                        "native" -> text(R.string.native_resolution)
                        else -> it
                    })
                }
                codec?.let { add(if (it.equals("hevc", true)) "H.265" else "H.264") }
                fps?.let { add("${it}fps") }
                bitrateKbps?.let { add("${it / 1000}Mbps") }
            }.joinToString(" 路 ")
            emitSnackbar(if (summary.isNotEmpty()) text(R.string.quality_updated_detail, summary) else text(R.string.quality_updated))
        }
    }

    fun requestMonitorPower(off: Boolean, expectedSessionId: String? = null) {
        viewModelScope.launch {
            if (expectedSessionId != null && controllerSessionManager.state.value.sessionId != expectedSessionId) return@launch
            val result = controllerSessionManager.requestMonitorPower(off, expectedSessionId)
            if (result.isFailure) {
                emitSnackbar(text(R.string.control_denied), isError = true)
            }
        }
    }

    // --- Settings Actions ---

    fun updateSettingsForm(transform: (SettingsFormState) -> SettingsFormState) = settings.edit(transform)

    fun notifyCopied(label: String) {
        emitSnackbar(text(R.string.copied, label))
    }

    private fun emitSnackbar(message: String, isError: Boolean = false) {
        _effects.tryEmit(UiEffect.Snackbar(message = message, isError = isError))
    }

    fun addFavorite(target: String, alias: String) =
        setRecentDevices(addFavoriteDevice(_uiState.value.recentDevices, target, alias))

    fun toggleFavorite(target: String) {
        if (classifyTargetInput(target) != TargetInputKind.DEVICE_ID) return
        setRecentDevices(orderRecentDevices(_uiState.value.recentDevices.map {
            if (sameTarget(it.target, target)) it.copy(favorite = !it.favorite) else it
        }.filter { it.favorite || it.lastUsedMs > 0 }))
    }

    private fun saveRecentDevice(entry: RecentDevice) =
        setRecentDevices(upsertRecentDevice(_uiState.value.recentDevices, entry))

    private fun setRecentDevices(items: List<RecentDevice>) {
        deviceHistory.save(items)
        _uiState.update { it.copy(recentDevices = items) }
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
