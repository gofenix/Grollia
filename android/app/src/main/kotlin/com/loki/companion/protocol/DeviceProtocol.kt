package com.loki.companion.protocol

import kotlinx.serialization.*
import kotlinx.serialization.json.*
import java.util.UUID

val wire = Json { encodeDefaults = true; explicitNulls = false; ignoreUnknownKeys = true }
fun uuid() = UUID.randomUUID().toString()

@Serializable
data class Envelope(
    val type: String, val session_id: String, val source_device_id: String,
    val device_id: String, val message_id: String = uuid(), val v: Int = 1
)
@Serializable
data class Capabilities(
    val accessibility: Boolean,
    val actions: List<String> = if (accessibility) listOf("ax.click", "ax.focus", "ax.set_text",
        "ax.scroll", "pointer.tap", "pointer.swipe", "key.press", "system.back", "app.open") else emptyList(),
    val human_takeover: String = "best_effort",
    val unicode_input: List<String> = listOf("ax_set_text"),
    val frames: Boolean = false
)
@Serializable
data class DeviceHello(val name: String, val capabilities: Capabilities, val generation: Long,
                       val display: Display, val device_kind: String = "android_phone", val connection_epoch: Long = 1)
// The v1 peer hello permits a partial display and no friendly name. Keep
// those fields optional only on receive; Android still publishes all metrics.
@Serializable
private data class PeerHello(
    val device_kind: String, val connection_epoch: Long, val capabilities: JsonObject,
    val display: PeerDisplay, val generation: Long? = null, val name: String? = null
)
@Serializable
private data class PeerDisplay(
    val width: Int? = null, val height: Int? = null, val scale: Float? = null, val display_epoch: Long? = null
)
@Serializable
data class Action(
    val kind: String, val node_id: String? = null, val text: String? = null,
    val x: Int? = null, val y: Int? = null, val end_x: Int? = null, val end_y: Int? = null,
    val key: String? = null, val delta: Int? = null, val app_id: String? = null
)
@Serializable
data class Command(val action_id: String, val generation: Long, val lease_id: String,
                   val observation_id: String, val action: Action)
@Serializable
enum class Status { executed, rejected, stale_generation, stale_observation, risk_blocked,
    confirmation_required, cancelled, outcome_unknown }
@Serializable
enum class Effect { not_dispatched, dispatched, verified, unknown }
@Serializable
enum class Reason { voice_soft_hold, human_takeover, explicit_stop, permission_revoked,
    connection_lost, lease_expired }
@Serializable
data class Receipt(val action_id: String, val generation: Long, val status: Status,
                   val effect: Effect = Effect.not_dispatched, val reason: String? = null)
@Serializable
data class Display(val width: Int, val height: Int, val scale: Float, val display_epoch: Long)
@Serializable
data class Lease(val lease_id: String, val expires_at_ms: Long, val holder_device_id: String)
@Serializable
data class RemoteNode(val id: String, val role: String, val label: String = "",
                      val bounds: List<Int> = emptyList(), val enabled: Boolean = true,
                      val clickable: Boolean = true, val editable: Boolean = true)
@Serializable
data class RemoteSnapshot(val observation_id: String, val generation: Long,
                          val nodes: List<RemoteNode>, val app: String = "")
@Serializable
data class Delta(val base_observation_id: String, val observation_id: String,
                 val generation: Long, val changed: List<RemoteNode>, val removed: List<String>)

inline fun <reified T> T.fields() = wire.encodeToJsonElement(this).jsonObject
fun JsonObject.str(key: String) = get(key)?.jsonPrimitive?.contentOrNull

// Validate before dispatch. Defaults used to construct outgoing frames must not
// silently repair incomplete or unsupported messages from the network.
fun JsonObject.validatedEnvelope(): Envelope {
    require(this["v"] == JsonPrimitive(1) && !str("message_id").isNullOrBlank())
    val envelope = wire.decodeFromJsonElement<Envelope>(this)
    require(envelope.session_id.isNotEmpty() && envelope.source_device_id.isNotEmpty() && envelope.device_id.isNotEmpty())
    when (envelope.type) {
        "device.hello" -> {
            val hello = wire.decodeFromJsonElement<PeerHello>(this)
            require((hello.display.width ?: 1) > 0 && (hello.display.height ?: 1) > 0)
            require((hello.display.display_epoch ?: 0) >= 0 && (hello.generation ?: 0) >= 0)
            hello.capabilities["actions"]?.let { wire.decodeFromJsonElement<List<String>>(it) }
            for (key in listOf("accessibility", "frames")) {
                hello.capabilities[key]?.let { wire.decodeFromJsonElement<Boolean>(it) }
            }
            require("connection_epoch" in this && hello.connection_epoch >= 0 && hello.device_kind in listOf("mac_desktop", "android_phone"))
        }
        "device.command" -> {
            val command = wire.decodeFromJsonElement<Command>(this)
            require(command.generation >= 0 && command.lease_id.isNotEmpty() && command.action_id.isNotEmpty() && command.observation_id.isNotEmpty())
            with(command.action) {
                require(when (kind) {
                    "ax.click", "ax.focus" -> !node_id.isNullOrEmpty()
                    "ax.set_text" -> !node_id.isNullOrEmpty() && text != null
                    "ax.scroll" -> delta != null
                    "pointer.tap" -> x != null && y != null
                    "pointer.swipe" -> x != null && y != null && end_x != null && end_y != null
                    "key.press" -> !key.isNullOrEmpty()
                    "app.open" -> !app_id.isNullOrEmpty()
                    "system.back" -> true
                    else -> false
                })
            }
        }
        "action.receipt" -> require("effect" in this && wire.decodeFromJsonElement<Receipt>(this).generation >= 0)
        "device.preempt" -> wire.decodeFromJsonElement<Reason>(getValue("reason"))
        "observation.snapshot" -> wire.decodeFromJsonElement<RemoteSnapshot>(this)
        "observation.delta" -> wire.decodeFromJsonElement<Delta>(this)
    }
    return envelope
}
