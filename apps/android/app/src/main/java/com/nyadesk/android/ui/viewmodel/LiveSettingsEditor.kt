package com.nyadesk.android.ui.viewmodel

import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.domain.devices.isPairingCode
import java.net.URI
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal fun validEndpoint(raw: String, optional: Boolean): Boolean {
    if (raw.isBlank()) return optional
    val uri = runCatching { URI(raw.trim()) }.getOrNull() ?: return false
    return uri.scheme in setOf("https", "http") && !uri.host.isNullOrBlank() &&
        uri.userInfo == null && uri.query == null && uri.fragment == null
}

private typealias Form = SettingsFormState
private class Field(
    val differs: (Form, Form) -> Boolean, val copyFrom: (Form, Form) -> Form,
    val patch: (Form) -> SettingsUpdate, val debounceMs: Long, val valid: (Form) -> Boolean,
)
private fun <T> field(read: (Form) -> T, set: Form.(T) -> Form, patch: (T) -> SettingsUpdate,
    debounceMs: Long = 0, valid: (Form) -> Boolean = { true }) = Field(
    { a, b -> read(a) != read(b) }, { dest, src -> dest.set(read(src)) },
    { patch(read(it)) }, debounceMs, valid,
)
private val fields = listOf(
    field(SettingsFormState::serverUrl, { copy(serverUrl = it) }, { SettingsUpdate(serverUrl = it.trim().trimEnd('/')) }, 500, { validEndpoint(it.serverUrl, false) }),
    field(SettingsFormState::relayUrl, { copy(relayUrl = it) }, { SettingsUpdate(relayUrl = it.trim().trimEnd('/')) }, 500, { validEndpoint(it.relayUrl, true) }),
    field(SettingsFormState::stunServersText, { copy(stunServersText = it) }, { SettingsUpdate(stun = it.lineSequence().map(String::trim).filter(String::isNotEmpty).toList()) }, 500),
    field(SettingsFormState::bitrateKbps, { copy(bitrateKbps = it) }, { SettingsUpdate(bitrateKbps = it) }, 200),
    field(
        SettingsFormState::pairing,
        { copy(pairing = it) },
        { SettingsUpdate(pairingMode = it.mode.wireValue, pairingCustomCode = it.customCode.takeIf(::isPairingCode).orEmpty()) },
        debounceMs = 400,
        valid = { it.pairing.canApply },
    ),
    field(SettingsFormState::autoAccept, { copy(autoAccept = it) }, { SettingsUpdate(autoAccept = it) }),
    field(SettingsFormState::allowControl, { copy(allowControl = it) }, { SettingsUpdate(allowControl = it) }),
    field(SettingsFormState::enableRelay, { copy(enableRelay = it) }, { SettingsUpdate(enableRelay = it) }),
    field(SettingsFormState::allowInsecureHttp, { copy(allowInsecureHttp = it) }, { SettingsUpdate(allowInsecureHttp = it) }),
    field(SettingsFormState::codec, { copy(codec = it) }, { SettingsUpdate(codec = it) }),
    field(SettingsFormState::resolution, { copy(resolution = it) }, { SettingsUpdate(resolution = it) }),
    field(SettingsFormState::fps, { copy(fps = it) }, { SettingsUpdate(fps = it) }),
)

/** Main-thread confined. Only changed fields cross the engine boundary. Debounce never cancels an in-flight write. */
internal class LiveSettingsEditor(
    private val scope: CoroutineScope,
    private val write: suspend (SettingsUpdate) -> Result<Unit>,
    private val render: (Form) -> Unit,
    private val reportFailure: (Throwable) -> Unit,
    private val onApplied: (SettingsUpdate) -> Unit = {},
) {
    private var confirmed = Form()
    private var draft = Form()
    private val pending = mutableMapOf<Field, Long>()
    private val writes = Mutex()
    var revision = 0L
        private set

    fun sync(readRevision: Long, snapshot: Form) {
        if (readRevision != revision) return
        for (field in fields) if (field !in pending) {
            confirmed = field.copyFrom(confirmed, snapshot)
            draft = field.copyFrom(draft, snapshot)
        }
        render(draft)
    }

    fun edit(transform: (Form) -> Form) {
        val before = draft
        val next = transform(before)
        if (before == next) return
        draft = next
        render(next)
        for (field in fields.filter { it.differs(before, next) }) {
            val token = ++revision
            pending[field] = token
            if (!field.valid(next)) continue // keep the draft and inline error; other fields remain editable
            scope.launch {
                delay(field.debounceMs)
                writes.withLock {
                    if (pending[field] != token) return@withLock
                    val patch = field.patch(next)
                    val result = write(patch)
                    revision++ // invalidate engine reads that started before this write completed
                    if (result.isSuccess) confirmed = field.copyFrom(confirmed, next)
                    if (pending[field] == token) {
                        pending.remove(field)
                        if (result.isFailure) {
                            draft = field.copyFrom(draft, confirmed)
                            render(draft)
                            reportFailure(result.exceptionOrNull()!!)
                        }
                    }
                    if (result.isSuccess) onApplied(patch)
                }
            }
        }
    }
}
