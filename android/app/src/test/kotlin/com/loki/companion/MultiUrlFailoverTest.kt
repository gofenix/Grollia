package com.loki.companion

import com.loki.companion.protocol.*
import com.loki.companion.transport.*
import com.loki.companion.ui.SavedLink
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import okhttp3.*
import okhttp3.mockwebserver.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class MultiUrlFailoverTest {
    private val pair = Pairing("token", "session", Peer("mac", "Desktop", "mac_desktop"))

    @Test fun oldVaultUsesSingleRoute() {
        val old = """{"url":"https://hub/","pair":${pair.fields()},"id":"phone"}"""
        val saved = wire.decodeFromString<SavedLink>(old)
        assertEquals(listOf(saved.url), saved.urls)
        assertTrue(saved.outbox.isEmpty())
    }

    @Test fun unavailableLanConnectsViaDiscoveredTail() = runBlocking {
        MockWebServer().use { tail ->
            val lan = MockWebServer()
            val first = lan.url("/").toString()
            lan.shutdown()
            val second = tail.url("/").toString()
            tail.enqueue(MockResponse().setBody("""{"reachable_urls":["$second","$first"],
                "endpoints":[{"url":"$second","kind":"tailscale"},{"url":"$first","kind":"lan"}]}"""))
            val discovery = PairingClient(second)
            discovery.discover()
            assertEquals("/api/homelab/info", tail.takeRequest().path)
            val saved = SavedLink(second, pair, "phone", urls = discovery.routes.map { it.toString() }, tailscale = discovery.tails)
            val restored = wire.decodeFromString<SavedLink>(wire.encodeToString(saved))
            val api = PairingClient(restored.url, restored.urls, restored.tailscale)
            assertEquals(first, api.base.toString())
            tail.enqueue(MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val f = wire.parseToJsonElement(text).jsonArray
                    if (f[3].jsonPrimitive.content == "phx_join")
                        webSocket.send("""[${f[0]},${f[1]},${f[2]},"phx_reply",{"status":"ok","response":{}}]""")
                }
            }))
            val connected = CountDownLatch(1)
            val client = HubChannelClient(api, pair, "phone", {
                DeviceHello("Android", Capabilities(true), 0, Display(1, 1, 1f, 1), connection_epoch = it)
            }, { if (it == "Connected") connected.countDown() }, { _, _ -> })
            try {
                client.connect()
                assertTrue(connected.await(6, TimeUnit.SECONDS))
                assertTrue(api.onTail())
                assertEquals(second, api.base.toString())
            } finally { client.close() }
        }
    }
}
