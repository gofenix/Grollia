package com.loki.companion.ui

import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.compose.runtime.*
import com.loki.companion.accessibility.LokiAccessibilityService
import com.loki.companion.execution.*
import com.loki.companion.protocol.*
import com.loki.companion.transport.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.*

object Session {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val arbiter = AndroidExecutionArbiter()
    private val executor = CommandExecutor(arbiter, GestureExecutor())
    private var service by mutableStateOf<LokiAccessibilityService?>(null)
    val accessible get() = service != null
    var status by mutableStateOf("Not paired")
    var mac by mutableStateOf("")
    private val control = MacControl()
    val remote get() = control.snapshot
    data class HomeJob(val id: String, val title: String, val status: String, val message: String? = null)
    var jobs by mutableStateOf(emptyList<HomeJob>())
        private set
    val conversation = Conversation()
    val controlStatus get() = control.status
    var macOnline by mutableStateOf(false)
        private set
    var visible = false

    fun homeChat(text: String): Boolean {
        val id = uuid()
        if (!macOnline || connection?.channel?.sendChat(id, text) != true) return false
        conversation.sent(id, text)
        scope.launch(Dispatchers.Main) {
            delay(120_000)
            conversation.timeout(id)
        }
        return true
    }

    fun homeJob(action: String, id: String? = null, text: String? = null) =
        macOnline && connection?.channel?.controlJob(action, id, text) == true

    internal fun homeEvent(event: String, data: JsonObject) {
        when (event) {
            "chat.delta", "chat.final", "chat.failed" -> conversation.receive(
                data.str("request_id") ?: return, event, data.str("text").orEmpty()
            )
            "jobs.event" -> {
                val id = data.str("job_id")?.takeIf { it.isNotBlank() } ?: return
                val update = HomeJob(id, data.str("title") ?: return, data.str("status") ?: return, data.str("message"))
                jobs = if (jobs.any { it.id == id }) jobs.map { if (it.id == id) update else it }
                       else jobs + update
            }
            "jobs.snapshot" -> jobs = (data["jobs"] as? JsonArray).orEmpty().mapNotNull {
                val row = it as? JsonObject ?: return@mapNotNull null
                HomeJob(row.str("job_id") ?: return@mapNotNull null,
                    row.str("title").orEmpty(), row.str("status").orEmpty(), row.str("message"))
            }
        }
    }

    var paired by mutableStateOf(false)
    var pairing by mutableStateOf(false)
    val held get() = control.held
    @Volatile var foreground: SessionService? = null
    @Volatile private var connection: Connection? = null
    @Volatile private var observation: Pair<String, String>? = null

    private class Connection(val api: PairingClient, val pair: Pairing, val id: String, val context: Context) {
        val peer = pair.paired_with.device_id
        lateinit var channel: HubChannelClient
        fun send(event: String, data: JsonObject, target: String = peer) = channel.send(event, target, data)
        fun display() = context.resources.displayMetrics.run { Display(widthPixels, heightPixels, density, 1) }
        suspend fun lease(): Lease? = api.devices(pair.device_token).firstOrNull { it.device_id == id }
            ?.active_lease?.takeIf { it.holder_device_id == peer && it.expires_at_ms > System.currentTimeMillis() }
    }

    fun pair(context: Context, url: String, code: String) {
        if (pairing || paired) return
        pairing = true
        status = "Pairing…"
        scope.launch {
            try {
                val api = PairingClient(url)
                val id = uuid()
                val pair = api.claim(code, id, Build.MODEL)
                val link = Connection(api, pair, id, context.applicationContext)
                link.channel = HubChannelClient(api, pair, id, { epoch ->
                    DeviceHello(Build.MODEL, Capabilities(accessible), arbiter.generation, link.display(), connection_epoch = epoch)
                }, { state ->
                    if (connection === link) {
                        if (state.startsWith("Hub rejected request")) control.reset(state)
                        else status = state
                        if (state == "Reconnecting") {
                            scope.launch(Dispatchers.Main) {
                                if (connection === link) conversation.interrupt()
                            }
                            preempt(Reason.connection_lost, false)
                            control.reset("connection_lost")
                            macOnline = false
                        }
                    }
                }, { event, data -> if (connection === link) receive(link, event, data) })
                withContext(Dispatchers.Main) {
                    context.startForegroundService(Intent(context, SessionService::class.java))
                    connection = link
                    paired = true
                    pairing = false
                    mac = pair.paired_with.device_name
                    resume()
                }
                link.channel.enableHomeLab { event, data ->
                    scope.launch(Dispatchers.Main) {
                        if (connection === link) homeEvent(event, data)
                    }
                }
                link.channel.connect()
                while (connection === link) {
                    runCatching { api.devices(pair.device_token).firstOrNull { it.device_id == link.peer } }
                        .onSuccess { if (connection === link) macOnline = it?.online == true }
                    delay(10_000)
                }
            } catch (_: Exception) { status = "Pairing failed. Check the Hub URL and code." }
            finally { if (!paired) pairing = false }
        }
    }

    fun disconnect() {
        val link = connection ?: return
        stop()
        connection = null
        link.channel.close()
        paired = false
        conversation.clear()
        jobs = emptyList()
        macOnline = false
        control.generation = 0
        control.reset("")
        mac = ""
        status = "Disconnected"
        link.context.stopService(Intent(link.context, SessionService::class.java))
        scope.launch {
            runCatching { link.api.revoke(link.pair.device_token, link.id) }
                .onFailure { if (!paired) status = "Disconnected locally · Hub revocation failed" }
        }
    }

    fun bind(value: LokiAccessibilityService?) {
        service = value
        if (value == null) interrupt()
        connection?.let { it.send("device.capabilities_changed", buildJsonObject {
            put("capabilities", Capabilities(accessible).fields())
        }, it.id) }
    }
    fun interrupt() = preempt(Reason.permission_revoked)
    fun touch() {
        if (!paired || foreground?.modal == true || held) return
        // The companion itself cannot be a remote target. Its own controls must
        // remain tappable without constantly re-triggering a takeover.
        if (visible && arbiter.state != com.loki.companion.execution.State.RUNNING) return
        preempt(if (executor.gestures.ambiguous(arbiter.generation)) Reason.voice_soft_hold else Reason.human_takeover)
    }
    fun stop() {
        preempt(Reason.explicit_stop)
        connection?.send("device.preempt", preemptFields(Reason.explicit_stop, control.generation))
        control.reset("explicit_stop")
    }
    fun resume() {
        arbiter.resume()
        control.resume()
        foreground?.updateHold()
        connection?.let { it.send("device.capabilities_changed", buildJsonObject {
            put("generation", arbiter.generation)
            put("capabilities", Capabilities(accessible).fields())
        }, it.id) }
    }
    private fun preemptFields(reason: Reason, generation: Long) = buildJsonObject {
        put("generation", generation); put("reason", reason.name); put("released_inputs", JsonArray(emptyList()))
    }
    private fun preempt(reason: Reason, notify: Boolean = true) {
        val generation = arbiter.preempt(reason)
        observation = null
        if (arbiter.state in listOf(com.loki.companion.execution.State.STOPPED,
            com.loki.companion.execution.State.HUMAN_HELD, com.loki.companion.execution.State.SOFT_HELD)) {
            control.pause()
        }
        foreground?.updateHold()
        if (notify) connection?.let { it.send("device.preempt", preemptFields(reason, generation), it.id) }
    }

    private fun receive(link: Connection, event: String, p: JsonObject) {
        val local = p.str("device_id") == link.id
        val peer = p.str("source_device_id") == link.peer
        when (event) {
            "device.hello", "device.capabilities_changed" -> if (peer) {
                control.generation = p.str("generation")?.toLongOrNull() ?: control.generation
                macOnline = true
            }
            "device.preempt" -> {
                val reason = Reason.valueOf(requireNotNull(p.str("reason")))
                if (local || reason == Reason.connection_lost) preempt(reason, false)
                if (!local) {
                    control.reset(reason.name)
                    if (reason == Reason.connection_lost) {
                        macOnline = false
                        scope.launch(Dispatchers.Main) {
                            if (connection === link) conversation.interrupt()
                        }
                    }
                    control.generation = p.str("generation")?.toLongOrNull() ?: control.generation
                }
            }
            "lease.granted" -> {
                val lease = wire.decodeFromJsonElement<Lease>(p)
                if (!local && lease.holder_device_id == link.id && control.granted(lease)) requestTree(link, lease)
                if (local && lease.holder_device_id == link.peer) register(lease)
            }
            "lease.acquire" -> if (local && peer) scope.launch {
                runCatching { link.lease() }.getOrNull()?.let { if (connection === link) register(it) }
            }
            "lease.release" -> if (local && peer) preempt(Reason.lease_expired, false)
            "observation.request" -> if (local && peer) observeLocal(link, p)
            "device.command" -> if (local && peer) command(link, wire.decodeFromJsonElement(p))
            "observation.snapshot" -> if (peer && local && !held) {
                val error = p.str("error")
                if (!error.isNullOrBlank()) control.reset(error)
                else control.observed(wire.decodeFromJsonElement<RemoteSnapshot>(p))
            }
            "observation.delta" -> if (peer && local && !held) {
                val delta = wire.decodeFromJsonElement<Delta>(p)
                val prev = remote
                if (prev == null) return
                if (prev.observation_id != delta.base_observation_id) observeMac()
                else {
                    val nodes = prev.nodes.associateBy { it.id }.toMutableMap()
                    delta.removed.forEach(nodes::remove)
                    delta.changed.forEach { nodes[it.id] = it }
                    control.observed(prev.copy(nodes = nodes.values.toList(), generation = delta.generation,
                        observation_id = delta.observation_id))
                }
            }
            "action.receipt" -> if (peer && local) control.receipt(p)
        }
    }

    private fun register(lease: Lease) {
        if (arbiter.acquire(lease)) scope.launch {
            delay((lease.expires_at_ms - System.currentTimeMillis()).coerceAtLeast(0))
            if (arbiter.expire(lease.lease_id)) observation = null
        }
    }

    private fun observeLocal(link: Connection, p: JsonObject) {
        val generation = arbiter.generation
        scope.launch {
            val tree = if (held) null else runCatching { service?.gate?.get() }.getOrNull()
            if (connection !== link || generation != arbiter.generation) return@launch
            val id = uuid()
            val max = p.str("max_nodes")?.toIntOrNull()?.coerceIn(0,120) ?: 120
            val snapshot = tree?.snapshot
            observation = snapshot?.let { id to it.hash }
            link.send("observation.snapshot", buildJsonObject {
                put("generation", generation); put("observation_id", id); put("display", link.display().fields())
                if (snapshot == null) {
                    put("nodes", JsonArray(emptyList())); put("degraded", true)
                    put("error", if (held) "held" else "accessibility_unavailable"); put("sha256", "0".repeat(64))
                } else {
                    snapshot.copy(nodes = snapshot.nodes.take(max),
                        truncated = snapshot.truncated || snapshot.nodes.size > max).fields().forEach { (k,v) -> put(k,v) }
                }
            })
        }
    }

    private fun command(link: Connection, c: Command) {
        scope.launch {
            val lease = runCatching { link.lease() }.getOrNull()
            if (link !== connection) return@launch
            if (lease != null && lease.lease_id == c.lease_id) register(lease)
            val result = arbiter.execute(c) {
                val s = service
                if (s == null || lease?.lease_id != c.lease_id || foreground == null ||
                    !android.provider.Settings.canDrawOverlays(s))
                    Receipt(c.action_id, c.generation, Status.rejected)
                else executor.run(s, c, observation?.takeIf { it.first == c.observation_id }?.second,
                    { request ->
                        link.send("action.receipt", Receipt(c.action_id, c.generation, Status.confirmation_required).fields())
                        foreground?.confirm(request) == true
                    }, { link.lease()?.lease_id == c.lease_id })
            }
            link.send("action.receipt", result.fields())
        }
    }

    fun observeMac() {
        if (!control.observe()) return
        val link = connection ?: return
        val lease = control.lease
        if (lease == null || lease.expires_at_ms <= System.currentTimeMillis()) {
            if (!link.send("lease.acquire", JsonObject(emptyMap()))) control.reset("offline")
        } else requestTree(link, lease)
    }
    private fun requestTree(link: Connection, lease: Lease) {
        if (held || control.lease != lease) return
        if (!link.send("observation.request", buildJsonObject {
            put("lease_id", lease.lease_id); put("generation", control.generation)
            put("max_nodes", 120); put("include_frame", false)
        })) control.reset("offline")
    }
    fun send(action: Action) {
        val command = control.begin(action) ?: return
        if (held) return
        if (connection?.send("device.command", command.fields()) != true) control.reset("offline")
    }
}
