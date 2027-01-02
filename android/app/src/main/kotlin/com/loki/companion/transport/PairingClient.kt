package com.loki.companion.transport

import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import java.util.concurrent.TimeUnit

@Serializable
data class Peer(val device_id: String, val device_name: String, val device_kind: String,
                val online: Boolean = false, val active_lease: Lease? = null)
@Serializable
data class Pairing(val device_token: String, val session_id: String, val paired_with: Peer)

internal fun isTail(host: String): Boolean =
    host.endsWith(".ts.net") || host.startsWith("fd7a:115c:a1e0:") ||
        (host.startsWith("100.") && host.substringAfter('.').substringBefore('.').toIntOrNull() in 64..127)

private fun isLocalEndpoint(host: String) = host == "localhost" || host.endsWith(".local") ||
    host == "::1" || host.startsWith("fe80:") || (':' in host && (host.startsWith("fc") || host.startsWith("fd"))) ||
    (host.all { it.isDigit() || it == '.' } && (host.startsWith("10.") || host.startsWith("127.") ||
        host.startsWith("192.168.") || (host.startsWith("172.") && host.split('.').getOrNull(1)?.toIntOrNull() in 16..31)))

class PairingClient(url: String, urls: List<String> = listOf(url), tailscale: Set<String> = emptySet()) {
    class Revoked : Exception()
    private val original = url.trim().toHttpUrl()
    @Volatile var base = original
        private set
    @Volatile var tails = tailscale
        private set
    @Volatile var routes = urls.ifEmpty { listOf(url) }.map { it.trim().toHttpUrl() }.distinct()
        private set
    init { selectFirst() }

    fun selectFirst() { base = routes.first() }
    fun advance() {
        val choices = routes
        base = choices[(choices.indexOf(base) + 1) % choices.size]
    }
    fun onTail() = base.toString() in tails || isTail(base.host)

    fun transportName(): String = when {
        onTail() -> "Tailscale"
        base.isHttps && !isLocalEndpoint(base.host) -> "HTTPS"
        else -> "LAN"
    }

    suspend fun discover() {
        val source = base
        val info = request("/api/homelab/info")
        if (base != source) return
        val kinds = linkedMapOf<HttpUrl, String>()
        fun add(raw: String?, kind: String? = null) {
            val candidate = runCatching { raw?.toHttpUrl() }.getOrNull() ?: return
            if ((original.isHttps && !candidate.isHttps) || candidate.username.isNotEmpty() ||
                candidate.password.isNotEmpty() || candidate.query != null || candidate.fragment != null) return
            kinds.putIfAbsent(candidate, kind ?: if (isTail(candidate.host)) "tailscale" else "lan")
        }
        (info["endpoints"] as? JsonArray)?.forEach {
            val row = it as? JsonObject ?: return@forEach
            add(row.str("url"), row.str("kind"))
        }
        (info["reachable_urls"] as? JsonArray)?.forEach { add((it as? JsonPrimitive)?.contentOrNull) }
        if (kinds.isEmpty()) return
        add(original.toString())
        add(source.toString())
        tails = kinds.filterValues { it == "tailscale" }.keys.map { it.toString() }.toSet()
        routes = kinds.keys.sortedBy { it.toString() in tails }
    }
    val http = OkHttpClient.Builder().followRedirects(false).connectTimeout(3, TimeUnit.SECONDS).callTimeout(8, TimeUnit.SECONDS).build()
    private suspend fun request(path: String, body: JsonObject? = null, token: String? = null) =
        withContext(Dispatchers.IO) {
            val request = Request.Builder().url(requireNotNull(base.resolve(path)))
            if (token != null) request.header("Authorization", "Bearer $token")
            if (body != null) request.post(body.toString().toRequestBody("application/json".toMediaType()))
            http.newCall(request.build()).execute().use {
                if (token != null && it.code == 401) throw Revoked()
                check(it.isSuccessful) { "Hub HTTP ${it.code}" }
                wire.parseToJsonElement(requireNotNull(it.body).string()).jsonObject
            }
        }
    suspend fun health() = request("/healthz")
    suspend fun start(id: String, name: String) = request("/api/pair/start", buildJsonObject {
        put("host_device_id", id); put("host_device_name", name); put("device_kind", "android_phone")
    })
    suspend fun claim(code: String, id: String, name: String): Pairing =
        wire.decodeFromJsonElement(request("/api/pair/claim", buildJsonObject {
            put("pair_code", code); put("device_id", id); put("device_name", name); put("device_kind", "android_phone")
        }))
    suspend fun revoke(token: String, id: String) =
        request("/api/pair/revoke", buildJsonObject { put("device_id", id) }, token)
    suspend fun devices(token: String): List<Peer> =
        wire.decodeFromJsonElement(request("/api/devices", token = token).getValue("devices"))
}
