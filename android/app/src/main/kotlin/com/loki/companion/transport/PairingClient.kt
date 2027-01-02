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

class PairingClient(url: String) {
    class Revoked : Exception()
    val base = url.trim().toHttpUrl()
    val http = OkHttpClient.Builder().followRedirects(false).callTimeout(8, TimeUnit.SECONDS).build()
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
