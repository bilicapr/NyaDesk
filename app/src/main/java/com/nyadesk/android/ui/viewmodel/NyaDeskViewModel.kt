package com.nyadesk.android.ui.viewmodel

import android.content.Intent
import androidx.annotation.StringRes
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.R
import com.nyadesk.android.core.AppContainer
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.HostSessionManager
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.data.devices.DeviceHistoryStore
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.addFavoriteDevice
import com.nyadesk.android.domain.devices.classifyTargetInput
import com.nyadesk.android.domain.devices.formatDeviceId
import com.nyadesk.android.domain.devices.normalizeTargetInput
import com.nyadesk.android.domain.devices.orderRecentDevices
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
                        emitSnackbar(text(R.string.load_info_failed, err.message ?: text(R.string.unknown_error)), isError = true)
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
        val cleanTarget = normalizeTargetInput(rawTarget)

        when (classifyTargetInput(cleanTarget)) {
            TargetInputKind.EMPTY -> {
                emitSnackbar(text(R.string.enter_target), isError = true)
                return
            }
            TargetInputKind.INVALID -> {
                emitSnackbar(text(R.string.invalid_target), isError = true)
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
                        label = if (cleanTarget.length == 9) formatDeviceId(cleanTarget) else cleanTarget,
                        lastUsedMs = System.currentTimeMillis(),
                        lastMode = mode,
                    )
                )
            }.onFailure { err ->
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
            _uiState.update { it.copy(isConnecting = false) }
        }
    }

    fun removeRecentDevice(target: String) {
        val updated = _uiState.value.recentDevices.filterNot { it.target.equals(target, ignoreCase = true) }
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
                refreshPairingCode(silent = true)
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
        if (_uiState.value.pairingCode.isBlank() || _uiState.value.pairingRemainingSec <= 0L) {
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
            _uiState.update { it.copy(isRefreshingPairing = true) }
            netTransport.createPairing()
                .onSuccess { pairing ->
                    applyPairingInfo(pairing.code, pairing.expiresAt)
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
            emitSnackbar(text(R.string.idr_requested))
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
            }.joinToString(" · ")
            emitSnackbar(if (summary.isNotEmpty()) text(R.string.quality_updated_detail, summary) else text(R.string.quality_updated))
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
            emitSnackbar(text(R.string.url_error), isError = true)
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
                    emitSnackbar(text(R.string.settings_saved))
                    refreshDeviceInfo(silent = true)
                }
                .onFailure { err ->
                    _uiState.update { state ->
                        state.copy(settingsForm = state.settingsForm.copy(isSaving = false))
                    }
                    emitSnackbar(text(R.string.settings_failed, err.message ?: text(R.string.unknown_error)), isError = true)
                }
        }
    }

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
            if (it.target == target) it.copy(favorite = !it.favorite) else it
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
