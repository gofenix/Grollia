package com.loki.companion.transport

import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import okhttp3.*
import java.util.concurrent.atomic.AtomicLong

@kotlinx.serialization.Serializable
data class ChatImage(val name: String, val data_base64: String, val mime: String = "image/jpeg")

internal fun chatPayload(requestId: String, text: String, threadId: String?, local: Boolean?,
                         attachments: List<ChatImage>) = buildJsonObject {
    put("request_id", requestId)
    put("text", text)
    threadId?.let { put("thread_id", it) }
    local?.let { put("local", it) }
    if (attachments.isNotEmpty()) put("attachments", wire.encodeToJsonElement(attachments))
}

class HubChannelClient(
    private val api: PairingClient, private val pairing: Pairing, val id: String,
    private val hello: (Long) -> DeviceHello, private val status: (String) -> Unit,
    private val receive: (String, JsonObject) -> Unit
) {
    private val home = "homelab:main"
    private var homeJoin: String? = null
    private var homeReady = false
    private var syncEnabled = false
    private var syncRef: String? = null
    private var homeFeed: ((String, JsonObject) -> Unit)? = null

    @Synchronized fun enableHomeLab(sync: Boolean = false, feed: (String, JsonObject) -> Unit) {
        homeFeed = feed
        syncEnabled = sync
        if (joined && homeJoin == null) joinHome()
    }

    private fun joinHome() {
        val ref = refs.incrementAndGet().toString()
        homeJoin = ref
        frame("phx_join", JsonObject(emptyMap()), ref, channel = home)
    }

    @Synchronized fun sync(): Boolean {
        if (!homeReady) return false
        val ref = refs.incrementAndGet().toString()
        syncRef = ref
        return frame("sync.request", JsonObject(emptyMap()), ref, channel = home)
    }

    private var voiceSession: String? = null
    private var voiceFeed: ((String, JsonObject) -> Unit)? = null
    private var voiceStart: String? = null

    // Audio frames can outlive their call. Only a current start or dictation
    // failure belongs to a UI, and never to the transport status.
    private val voiceRefs = linkedMapOf<String, String?>()
    private var transcription: Pair<String, CompletableDeferred<JsonObject>>? = null

    private fun voiceFrame(event: String, data: JsonObject, ref: String = refs.incrementAndGet().toString()): Boolean {
        if (!homeReady || !frame(event, data, ref, channel = home)) return false
        voiceRefs[ref] = data.str("request_id")
        if (voiceRefs.size > 1024) voiceRefs.remove(voiceRefs.keys.first())
        return true
    }

    @Synchronized fun beginTranscription(request: String): Deferred<JsonObject>? {
        if (!homeReady || transcription != null || voiceSession != null) return null
        return CompletableDeferred<JsonObject>().also { transcription = request to it }
    }

    @Synchronized fun transcribeChunk(request: String, seq: Int, bytes: ByteArray): Boolean {
        if (transcription?.first != request || bytes.size !in 2..32000 || bytes.size % 2 != 0) return false
        return voiceFrame("voice.transcribe_chunk", buildJsonObject {
            put("request_id", request)
            put("sample_rate", 16000)
            put("seq", seq)
            put("pcm16_base64", java.util.Base64.getEncoder().encodeToString(bytes))
        })
    }

    @Synchronized fun commitTranscription(request: String) =
        transcription?.first == request && voiceFrame("voice.transcribe_commit", buildJsonObject {
            put("request_id", request)
            put("sample_rate", 16000)
        })

    @Synchronized fun cancelTranscription(request: String) {
        if (transcription?.first != request) return
        voiceFrame("voice.transcribe_cancel", buildJsonObject { put("request_id", request) })
        finishTranscription(request)
    }

    private fun finishTranscription(request: String?, result: JsonObject? = null) {
        val (id, deferred) = transcription ?: return
        if (request != id) return
        transcription = null
        deferred.complete(result ?: buildJsonObject { put("request_id", id); put("error", "unavailable") })
    }

    // Receiver only enqueues frames. Never wait for audio hardware on OkHttp's reader.
    @Synchronized fun startVoice(session: String, thread: String, feed: (String, JsonObject) -> Unit): Boolean {
        if (!homeReady || voiceSession != null || transcription != null) return false
        val ref = refs.incrementAndGet().toString()
        if (!voiceFrame("voice.start", buildJsonObject {
            put("voice_session_id", session)
            put("thread_id", thread)
            put("sample_rate", 16000)
        }, ref)) return false
        voiceSession = session
        voiceFeed = feed
        voiceStart = ref
        return true
    }

    @Synchronized fun sendVoice(session: String, event: String, data: JsonObject): Boolean {
        if (!homeReady || session != voiceSession || event !in listOf("voice.audio", "voice.barge_in")) return false
        val payload = JsonObject(data + ("voice_session_id" to JsonPrimitive(session)))
        return voiceFrame(event, payload)
    }

    @Synchronized fun stopVoice(session: String) {
        if (session != voiceSession) return
        voiceFrame("voice.stop", buildJsonObject { put("voice_session_id", session) })
        clearVoice()
    }

    private fun clearVoice(failed: Boolean = false) {
        if (failed) voiceFeed?.invoke("voice.state", buildJsonObject { put("phase", "error") })
        voiceSession = null
        voiceFeed = null
        voiceStart = null
    }

    private val chatRefs = mutableMapOf<String, String>()

    @Synchronized fun sendChat(requestId: String, text: String, threadId: String? = null, local: Boolean? = null,
                               attachments: List<ChatImage> = emptyList()): Boolean {
        val ref = refs.incrementAndGet().toString()
        val sent = homeReady && frame("chat.send", chatPayload(requestId, text, threadId, local, attachments), ref, channel = home)
        if (sent) chatRefs[ref] = requestId
        return sent
    }

    @Synchronized fun controlJob(action: String, jobId: String? = null, text: String? = null,
                                 threadId: String? = null, local: Boolean? = null) =
        homeReady && frame("jobs.control", buildJsonObject {
            put("action", action)
            threadId?.let {
                put("thread_id", it)
                put("request_id", uuid())
            }
            local?.let { put("local", it) }
            jobId?.let { put("job_id", it) }
            text?.let { put("text", it) }
        }, refs.incrementAndGet().toString(), channel = home)

    private val topic = "device:session:${pairing.session_id}"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val refs = AtomicLong()
    private var epoch = 0L
    private var socket: WebSocket? = null
    private var join = ""
    private var joined = false
    private var heartbeat: String? = null
    private var timer: Job? = null
    private var backoff = 1000L

    @Synchronized fun connect() {
        if (!scope.isActive || socket != null) return
        epoch = maxOf(epoch + 1, System.currentTimeMillis())
        join = refs.incrementAndGet().toString()
        val url = api.base.newBuilder().encodedPath("/socket/websocket").query(null)
            .addQueryParameter("token", pairing.device_token).addQueryParameter("vsn", "2.0.0").build()
        socket = api.http.newWebSocket(Request.Builder().url(url).build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) = opened(webSocket)
            override fun onMessage(webSocket: WebSocket, text: String) {
                runCatching { message(webSocket, text) }.onFailure { status("Invalid Hub message") }
            }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = lost(webSocket)
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = lost(webSocket)
        })
    }
    @Synchronized private fun opened(ws: WebSocket) {
        if (ws !== socket) return
        frame("phx_join", JsonObject(emptyMap()), join)
        timer = scope.launch {
            while (isActive) {
                delay(20_000)
                beat(ws)
            }
        }
    }
    @Synchronized private fun beat(ws: WebSocket) {
        if (ws !== socket) return
        if (!joined || heartbeat != null) return lost(ws)
        if (homeFeed != null && homeJoin == null) joinHome()
        heartbeat = refs.incrementAndGet().toString()
        // Phoenix v2 names the phx_heartbeat event "heartbeat" on topic "phoenix".
        frame("heartbeat", JsonObject(emptyMap()), heartbeat!!, true)
    }
    private fun frame(event: String, payload: JsonObject, ref: String, beat: Boolean = false, channel: String = topic) =
        socket?.send(buildJsonArray {
            add(if (beat) JsonNull else JsonPrimitive(if (channel == home) homeJoin else join)); add(ref)
            add(if (beat) "phoenix" else channel); add(event); add(payload)
        }.toString()) == true

    @Synchronized fun send(event: String, target: String, data: JsonObject): Boolean {
        if (!joined) return false
        val payload = JsonObject(data + Envelope(event, pairing.session_id, id, target).fields() +
            ("connection_epoch" to JsonPrimitive(epoch)))
        return frame(event, payload, refs.incrementAndGet().toString())
    }

    @Synchronized private fun message(ws: WebSocket, text: String) {
        if (socket !== ws) return
        val f = wire.parseToJsonElement(text).jsonArray
        require(f.size == 5)
        val ref = f[1].jsonPrimitive.contentOrNull
        val event = f[3].jsonPrimitive.content
        val payload = f[4].jsonObject
        if (f[2].jsonPrimitive.content == "phoenix" && ref == heartbeat && event == "phx_reply") {
            heartbeat = null
            if (joined && payload.str("status") == "ok") status("Connected")
            return
        }
        if (f[2].jsonPrimitive.content == home) {
            if (homeJoin == null || f[0].jsonPrimitive.contentOrNull != homeJoin) return
            when (event) {
                "phx_reply" -> {
                    val ok = payload.str("status") == "ok"
                    if (ok) status("Connected")
                    if (ref != null && voiceRefs.containsKey(ref)) {
                        val request = voiceRefs.remove(ref)
                        if (!ok && request != null) finishTranscription(request)
                        if (ref != voiceStart) return
                    }
                    if (ref != null && ref == voiceStart) {
                        voiceStart = null
                        if (payload.str("status") != "ok") clearVoice(failed = true)
                        return
                    }
                    if (ref == homeJoin) {
                        homeReady = payload.str("status") == "ok"
                        if (!homeReady) homeJoin = null else if (syncEnabled) sync()
                    }
                    if (syncRef != null && ref == syncRef) {
                        syncRef = null
                        if (payload.str("status") != "ok" && payload["response"]?.jsonObject?.str("reason") != "offline")
                            homeFeed?.invoke("sync.unsupported", JsonObject(emptyMap()))
                        return
                    }
                    val chat = chatRefs.remove(ref)
                    if (payload.str("status") != "ok") {
                        if (chat != null) homeFeed?.invoke("chat.failed", buildJsonObject { put("request_id", chat) })
                        // Unknown and duplicate replies can be late voice frames.
                    }
                }
                "phx_close", "phx_error" -> {
                    homeReady = false
                    homeJoin = null
                    lost(ws)
                }
                "voice.transcript" -> if (homeReady) {
                    status("Connected")
                    finishTranscription(payload.str("request_id"), payload)
                }
                "voice.state", "voice.caption", "voice.agent_audio" -> {
                    if (homeReady && voiceSession != null && payload.str("voice_session_id") == voiceSession) {
                        status("Connected")
                        voiceFeed?.invoke(event, payload)
                        if (event == "voice.state" && payload.str("phase") in listOf("ended", "error")) clearVoice()
                    }
                }
                "chat.delta", "chat.final", "chat.failed", "jobs.snapshot", "jobs.event",
                "bots.snapshot", "history.snapshot", "history.update" ->
                    if (homeReady) {
                        status("Connected")
                        homeFeed?.invoke(event, payload)
                    }
            }
            return
        }
        if (f[2].jsonPrimitive.content != topic || f[0].jsonPrimitive.contentOrNull != join) return
        when (event) {
            "phx_close", "phx_error" -> lost(ws)
            "phx_reply" -> {
                if (payload.str("status") != "ok") {
                    if (ref == join) lost(ws) else status("Hub rejected request: ${payload["response"]?.jsonObject?.str("reason")}")
                } else if (ref == join) {
                    joined = true
                    backoff = 1000L
                    send("device.hello", id, hello(epoch).fields())
                    if (homeFeed != null) joinHome()
                    status("Connected")
                } else if (joined) status("Connected")
            }
            else -> {
                if (event == "presence_state" || event == "presence_diff") return
                val e = payload.validatedEnvelope()
                if (joined && e.v == 1 && e.type == event && e.session_id == pairing.session_id &&
                    (e.source_device_id == pairing.paired_with.device_id || e.source_device_id == id)) receive(event, payload)
            }
        }
    }
    @Synchronized fun networkChanged() {
        socket?.let { lost(it, true) }
        api.selectFirst()
        connect()
    }

    @Synchronized private fun lost(ws: WebSocket, networkChanged: Boolean = false) {
        if (ws !== socket) return
        if (!networkChanged) {
            if (joined) api.selectFirst() else api.advance()
        }
        clearVoice(failed = true)
        finishTranscription(transcription?.first)
        voiceRefs.clear()
        chatRefs.clear()
        homeJoin = null
        homeReady = false
        joined = false
        heartbeat = null
        socket = null
        timer?.cancel()
        ws.cancel()
        status("Reconnecting")
        if (networkChanged) return
        val wait = backoff
        backoff = (backoff * 2).coerceAtMost(30_000)
        scope.launch { delay(wait); connect() }
    }
    @Synchronized fun close() {
        scope.cancel()
        clearVoice(failed = true)
        finishTranscription(transcription?.first)
        voiceRefs.clear()
        chatRefs.clear()
        homeJoin = null
        homeReady = false
        joined = false
        socket?.cancel()
        socket = null
    }
}
