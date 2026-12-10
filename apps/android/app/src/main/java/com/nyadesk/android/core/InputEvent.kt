package com.nyadesk.android.core

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonClassDiscriminator

/**
 * Input events matching NyaDesk Protocol v0.2 §2.2:
 *
 * ```json
 * {"session_id":"...","event":{"kind":"key","code":4,"down":true}}
 * {"session_id":"...","event":{"kind":"mouse_move","x":0.5,"y":0.5,"screen":0}}
 * {"session_id":"...","event":{"kind":"mouse_button","button":1,"down":true}}
 * {"session_id":"...","event":{"kind":"wheel","dx":0,"dy":-1}}
 * {"session_id":"...","event":{"kind":"key_text","text":"你好"}}
 * ```
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
@JsonClassDiscriminator("kind")
sealed interface InputEvent {

    @Serializable
    @SerialName("key")
    data class Key(
        val code: Int,
        val down: Boolean,
    ) : InputEvent

    @Serializable
    @SerialName("mouse_move")
    data class MouseMove(
        val x: Double,
        val y: Double,
        val screen: Int = 0,
    ) : InputEvent

    @Serializable
    @SerialName("mouse_button")
    data class MouseButton(
        val button: Int,
        val down: Boolean,
    ) : InputEvent

    @Serializable
    @SerialName("wheel")
    data class Wheel(
        val dx: Double,
        val dy: Double,
    ) : InputEvent

    @Serializable
    @SerialName("key_text")
    data class KeyText(
        val text: String,
    ) : InputEvent

    fun toJson(): String = ProtocolJson.encodeToString(serializer(), this)

    fun toEnvelopeJson(sessionId: String): String =
        InputEnvelope(sessionId = sessionId, event = this).toJson()

    companion object {
        const val BUTTON_LEFT = 1
        const val BUTTON_RIGHT = 2
        const val BUTTON_MIDDLE = 3
        const val BUTTON_BACK = 4
        const val BUTTON_FORWARD = 5

        fun fromJson(json: String): InputEvent =
            ProtocolJson.decodeFromString(serializer(), json)
    }
}

@Serializable
data class InputEnvelope(
    @SerialName("session_id")
    val sessionId: String,
    val event: InputEvent,
) {
    fun toJson(): String = ProtocolJson.encodeToString(serializer(), this)

    companion object {
        fun fromJson(json: String): InputEnvelope =
            ProtocolJson.decodeFromString(serializer(), json)
    }
}
