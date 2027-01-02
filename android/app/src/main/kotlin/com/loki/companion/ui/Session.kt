package com.loki.companion.ui

import android.content.Context
import android.content.Intent
import android.os.Build
import android.net.ConnectivityManager
import android.net.Network
import kotlinx.coroutines.flow.MutableSharedFlow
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
    @kotlinx.serialization.Serializable data class HomeJob(val id: String, val title: String, val status: String, val message: String? = null)
    internal val inbox = Inbox()
    private val persistence = Dispatchers.IO.limitedParallelism(1)
    private var attemptedRestore = false
    var restoring by mutableStateOf(true)
        private set
    var unsupported by mutableStateOf(false)
        private set
    var storageError by mutableStateOf(false)
        private set
    val controlStatus get() = control.status
    var macOnline by mutableStateOf(false)
        private set
    var visible = false
    var transport by mutableStateOf<String?>(null)
        private set
    internal val replies = MutableSharedFlow<Pair<String, String>>(extraBufferCapacity = 8)
    private data class Delivery(val event: String, val preview: String, val time: Long)
    private val recent = mutableMapOf<String, Delivery>()

    private fun flush(link: Connection) {
        if (connection !== link || !macOnline) return
        inbox.flush { link.channel.sendChat(it.id, it.text, it.thread, it.local, it.attachments) }
    }

    private fun persist(link: Connection) {
        val state = SavedLink(link.url, link.pair, link.id, inbox.pending, inbox.watermarks,
            link.api.routes.map { it.toString() }, link.api.tails)
        scope.launch(persistence) {
            if (connection !== link) return@launch
            val saved = runCatching { PairingVault(link.context).save(state) }.isSuccess
            withContext(Dispatchers.Main) {
                if (connection === link) {
                    storageError = !saved
                    if (saved && inbox.pending == state.outbox) flush(link)
                }
            }
        }
    }

    internal fun homeChat(bot: Bot, text: String, images: List<ChatImage>): Boolean {
        val link = connection ?: return false
        val outgoing = Outgoing(bot.id, uuid(), text, bot.local, attachments = images)
        if (!inbox.queue(outgoing)) return false
        cachePhotos(link, outgoing)
        persist(link)
        return true
    }

    internal val thumbnails get() = connection?.thumbnails

    private fun cachePhotos(link: Connection, outgoing: Outgoing) {
        if (outgoing.attachments.isEmpty()) return
        scope.launch(persistence) {
            if (connection === link) runCatching {
                link.thumbnails.save(outgoing.thread, outgoing.id, outgoing.attachments)
            }
        }
    }

    internal fun retry(id: String) {
        inbox.retry(id)
        connection?.let(::persist)
    }

    internal fun discard(id: String) {
        inbox.discard(id)
        connection?.let(::persist)
    }

    internal fun homeJob(bot: Bot, action: String, id: String, text: String? = null) =
        macOnline && inbox.synced && connection?.channel?.controlJob(action, id, text, bot.id, bot.local) == true

    val endpoint get() = connection?.api?.base?.let { "${it.host}:${it.port}" }.orEmpty()
    val hub: HubChannelClient? get() = connection?.channel

    fun refresh() = connection?.channel?.sync() == true

    fun markRead(thread: String) {
        if (inbox.watermarks[thread]?.unread != true) return
        inbox.read(thread)
        connection?.let(::persist)
    }

    // Coalesce bursts without starving a long response. Only read Compose state on Main.
    private var historyWrite: Job? = null
    private fun cacheHistory(link: Connection) {
        if (historyWrite?.isActive == true) return
        historyWrite = scope.launch(Dispatchers.Main) {
            delay(150)
            if (connection !== link) return@launch
            val snapshot = History(link.id, inbox.bots, inbox.timelines.toMap())
            historyWrite = null
            withContext(persistence) {
                if (connection === link) runCatching { link.cache.save(snapshot) }
            }
        }
    }

    private fun applyFeed(link: Connection, event: String, data: JsonObject) {
        if (connection !== link) return
        if (status != "Reconnecting") status = "Connected"
        if (event == "sync.unsupported") unsupported = true
        if (event == "bots.snapshot") {
            unsupported = false
            macOnline = true
        }
        val previous = inbox.pending
        val before = inbox.watermarks
        val oldBots = inbox.bots
        val updated = inbox.apply(event, data)
        if (event == "bots.snapshot" || event.startsWith("history.") || event.startsWith("jobs.")) cacheHistory(link)
        if (event == "bots.snapshot") {
            val scopes = inbox.bots.associate { it.id to it.local }
            recent.keys.retainAll(scopes.keys)
            val removed = oldBots.filter { scopes[it.id] != it.local }.map { it.id }.toSet()
            if (removed.isNotEmpty()) scope.launch(persistence) {
                if (connection === link) runCatching { link.thumbnails.removeThreads(removed) }
            }
        }
        val incoming = updated ?: if (event == "chat.final" && inbox.synced) {
            data.str("thread_id")?.lowercase() ?: previous.find { it.id == data.str("request_id") }?.thread
        } else null
        if (incoming != null && inbox.bots.any { it.id == incoming }) {
            val mark = before[incoming]
            val line = if (updated != null) inbox.timelines[incoming]?.lines?.lastOrNull {
                !it.user && it.status == "completed" && (it.sequence > (mark?.sequence ?: -1) || it.id in mark?.active.orEmpty())
            } else null
            val text = line?.text ?: data.str("text") ?: data.str("preview").orEmpty()
            val preview = data.str("preview")?.takeIf { it.isNotBlank() } ?: text
            val now = android.os.SystemClock.elapsedRealtime()
            val last = recent[incoming]
            // The same completion can arrive on both chat.final and history.update.
            val summary = singleLinePreview(preview.take(512)).take(120)
            val duplicate = summary.isNotBlank() && last != null && last.event != event &&
                last.preview == summary && now - last.time < 5000
            if (duplicate) recent.remove(incoming) else {
                recent[incoming] = Delivery(event, summary, now)
                if (visible && inbox.selected == incoming) {
                    if (text.isNotBlank()) replies.tryEmit(incoming to text)
                } else if (!visible) foreground?.notifyMessage(incoming,
                    data.str("bot_name") ?: inbox.bots.first { it.id == incoming }.title, preview)
            }
            if (visible && inbox.selected == incoming) inbox.read(incoming)
        }
        if (previous != inbox.pending || before !== inbox.watermarks) persist(link)
        else if (event == "history.snapshot") flush(link)
    }

    var paired by mutableStateOf(false)
    var pairing by mutableStateOf(false)
    private var executing by mutableStateOf(false)
    val activeRemoteControl get() = control.active || executing
    val held get() = control.held
    @Volatile var foreground: SessionService? = null
    @Volatile private var connection: Connection? = null
    @Volatile private var observation: Pair<String, String>? = null

    private class Connection(val api: PairingClient, val pair: Pairing, val id: String, val context: Context, val url: String,
                             val thumbnails: ThumbnailStore) {
        val cache = LocalCache(context.noBackupFilesDir)
        val networks = context.getSystemService(ConnectivityManager::class.java)
        val callback = object : ConnectivityManager.NetworkCallback() {
            private var current = networks.activeNetwork
            override fun onAvailable(network: Network) {
                if (network != current && connection === this@Connection) channel.networkChanged()
                current = network
            }
            override fun onLost(network: Network) { if (network == current) current = null }
        }
        val peer = pair.paired_with.device_id
        lateinit var channel: HubChannelClient
        fun send(event: String, data: JsonObject, target: String = peer) = channel.send(event, target, data)
        fun display() = context.resources.displayMetrics.run { Display(widthPixels, heightPixels, density, 1) }
        suspend fun lease(): Lease? = api.devices(pair.device_token).firstOrNull { it.device_id == id }
            ?.active_lease?.takeIf { it.holder_device_id == peer && it.expires_at_ms > System.currentTimeMillis() }
    }

    fun restore(context: Context) {
        if (attemptedRestore || paired || pairing) return
        attemptedRestore = true
        val app = context.applicationContext
        scope.launch(Dispatchers.Main) {
            try {
                val history = async(Dispatchers.IO) { LocalCache(app.noBackupFilesDir).load() }
                val saved = withContext(persistence) { PairingVault(app).load() } ?: return@launch
                val cached = history.await()?.takeIf { it.owner == saved.id }
                val photos = withContext(Dispatchers.IO) { ThumbnailStore(app.cacheDir, saved.id).apply { refresh() } }
                if (!paired && !pairing) connect(app, saved, true, cached, photos)
            } catch (_: Exception) {
                status = "Restore failed"
            } finally { restoring = false }
        }
    }

    fun pair(context: Context, url: String, code: String) {
        if (pairing || paired || restoring) return
        pairing = true
        status = "Pairing…"
        val app = context.applicationContext
        scope.launch(Dispatchers.Main) {
            try {
                val api = PairingClient(url)
                val id = uuid()
                val pair = api.claim(code, id, Build.MODEL)
                runCatching { api.discover() }
                val saved = SavedLink(api.base.toString(), pair, id, urls = api.routes.map { it.toString() },
                    tailscale = api.tails)
                try {
                    withContext(persistence) { PairingVault(app).save(saved) }
                    connect(app, saved, restoringLink = false)
                } catch (e: Exception) {
                    runCatching { withContext(persistence) { PairingVault(app).clear() } }
                    runCatching { api.revoke(pair.device_token, id) }
                    throw e
                }
            } catch (_: Exception) { status = "Pairing failed. Check the Hub URL and code." }
            finally { pairing = false }
        }
    }

    private fun connect(app: Context, saved: SavedLink, restoringLink: Boolean, cached: History? = null,
                        photos: ThumbnailStore = ThumbnailStore(app.cacheDir, saved.id)) {
        val api = PairingClient(saved.url, saved.urls, saved.tailscale)
        val pair = saved.pair
        val link = Connection(api, pair, saved.id, app, saved.url, photos)
        link.channel = HubChannelClient(api, pair, saved.id, { epoch ->
            DeviceHello(Build.MODEL, Capabilities(accessible), arbiter.generation, link.display(), connection_epoch = epoch)
        }, { state ->
            if (connection === link) {
                if (state.startsWith("Hub rejected request")) control.reset(state)
                else status = state
                if (state == "Connected" && transport == null) {
                    transport = api.transportName()
                    scope.launch {
                        runCatching { api.discover() }.onSuccess {
                            withContext(Dispatchers.Main) {
                                if (connection === link) {
                                    if (status == "Connected") transport = api.transportName()
                                    persist(link)
                                }
                            }
                        }
                    }
                }
                if (state == "Reconnecting") {
                    transport = null
                    scope.launch(Dispatchers.Main) { if (connection === link) inbox.disconnected() }
                    preempt(Reason.connection_lost, false)
                    control.reset("connection_lost")
                    macOnline = false
                }
            }
        }, { event, data -> if (connection === link) receive(link, event, data) })
        if (foreground == null) app.startForegroundService(Intent(app, SessionService::class.java))
        cached?.let(inbox::hydrate)
        inbox.restore(saved.outbox, saved.marks)
        saved.outbox.forEach { cachePhotos(link, it) }
        transport = null
        connection = link
        paired = true
        mac = pair.paired_with.device_name
        status = "Reconnecting"
        if (restoringLink) preempt(Reason.explicit_stop, false) else resume()
        link.channel.enableHomeLab(sync = true) { event, data ->
            scope.launch(Dispatchers.Main) {
                runCatching { applyFeed(link, event, data) }.onFailure { status = "Invalid Hub message" }
            }
        }
        runCatching { link.networks.registerDefaultNetworkCallback(link.callback) }
        link.channel.connect()
        scope.launch {
            while (connection === link) {
                val endpoint = api.base
                runCatching { api.devices(pair.device_token).firstOrNull { it.device_id == link.peer } }
                    .onSuccess { peer ->
                        if (connection === link && endpoint == api.base) {
                            val online = peer?.online == true
                            if (online && !macOnline) link.channel.sync()
                            macOnline = online
                        }
                    }.onFailure { error ->
                        if (error is PairingClient.Revoked) withContext(Dispatchers.Main) {
                            if (connection === link && endpoint == api.base) disconnect(false)
                        }
                    }
                delay(10_000)
            }
        }
    }

    fun disconnect(revoke: Boolean = true) {
        val link = connection ?: return
        stop()
        connection = null
        runCatching { link.networks.unregisterNetworkCallback(link.callback) }
        link.channel.close()
        transport = null
        recent.clear()
        paired = false
        inbox.clear()
        unsupported = false
        storageError = false
        foreground?.clearNotifications()
        historyWrite?.cancel()
        historyWrite = null
        scope.launch(persistence) {
            runCatching { PairingVault(link.context).clear() }
            runCatching { link.cache.clear() }
            runCatching { link.thumbnails.clear() }
            BitmapPool.evictAll()
        }
        macOnline = false
        control.generation = 0
        control.reset("")
        mac = ""
        status = if (revoke) "Disconnected" else "Revoked"
        link.context.stopService(Intent(link.context, SessionService::class.java))
        if (!revoke) return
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
                if (event == "device.hello") link.channel.sync()
            }
            "device.preempt" -> {
                val reason = Reason.valueOf(requireNotNull(p.str("reason")))
                if (local || reason == Reason.connection_lost) preempt(reason, false)
                if (!local) {
                    control.reset(reason.name)
                    if (reason == Reason.connection_lost) {
                        macOnline = false
                        scope.launch(Dispatchers.Main) {
                            if (connection === link) inbox.disconnected()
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
                else try {
                    executing = true
                    executor.run(s, c, observation?.takeIf { it.first == c.observation_id }?.second,
                        { request ->
                            link.send("action.receipt", Receipt(c.action_id, c.generation, Status.confirmation_required).fields())
                            foreground?.confirm(request) == true
                        }, { link.lease()?.lease_id == c.lease_id })
                } finally {
                    executing = false
                }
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
