package com.loki.companion

import com.loki.companion.protocol.*
import com.loki.companion.transport.*
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import okhttp3.*
import okhttp3.mockwebserver.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class HubChannelClientTest {
    @Test fun claimDevicesRevoke() = runBlocking {
        MockWebServer().use { hub ->
            val api = PairingClient(hub.url("/").toString())
            val peer = Peer("mac","Desktop","mac_desktop")
            val pair = Pairing("token","session",peer)
            hub.enqueue(MockResponse().setBody(pair.fields().toString()))
            hub.enqueue(MockResponse().setBody("""{"devices":[${peer.fields()}]}"""))
            hub.enqueue(MockResponse().setBody("""{"revoked":true}"""))
            assertEquals(pair, api.claim("010203","phone","Android"))
            val claim = hub.takeRequest()
            assertEquals("/api/pair/claim", claim.path)
            assertEquals("010203", wire.parseToJsonElement(claim.body.readUtf8()).jsonObject.str("pair_code"))
            assertEquals(listOf(peer), api.devices("token"))
            assertEquals("Bearer token", hub.takeRequest().getHeader("Authorization"))
            api.revoke("token","phone")
            assertEquals("/api/pair/revoke", hub.takeRequest().path)
        }
    }

    @Test fun phoenixV2JoinDuplexAndReconnect() {
        MockWebServer().use { hub ->
            val api = PairingClient(hub.url("/").toString())
            val pair = Pairing("token","session",Peer("mac","Desktop","mac_desktop"))
            val frames = LinkedBlockingQueue<JsonArray>()
            val events = LinkedBlockingQueue<String>()
            val sockets = LinkedBlockingQueue<WebSocket>()
            val listener = object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val f = wire.parseToJsonElement(text).jsonArray
                    if (f[3].jsonPrimitive.content == "phx_join") {
                        if (f[2].jsonPrimitive.content != "homelab:main") sockets.add(webSocket)
                        webSocket.send("""[${f[0]},${f[1]},${f[2]},"phx_reply",{"status":"ok","response":{}}]""")
                    }
                    // Queue the join reply before the test can send its first channel event.
                    frames.add(f)
                }
            }
            repeat(2) { hub.enqueue(MockResponse().withWebSocketUpgrade(listener)) }
            val client = HubChannelClient(api,pair,"phone", {
                DeviceHello("Android",Capabilities(true),0,Display(1,1,1f,1),connection_epoch = it)
            }, {}, { event,_ -> events.add(event) })
            fun next() = requireNotNull(frames.poll(5,TimeUnit.SECONDS))
            try {
                client.enableHomeLab { event, _ -> events.add(event) }
                client.connect()
                var previous = 0L
                repeat(2) {
                    val join = next()
                    assertEquals(5,join.size)
                    assertEquals("device:session:session",join[2].jsonPrimitive.content)
                    assertEquals("/socket/websocket?token=token&vsn=2.0.0",hub.takeRequest().path)
                    val socket = sockets.take()
                    val epoch = next()[4].jsonObject.getValue("connection_epoch").jsonPrimitive.long
                    val home = next()
                    assertEquals("homelab:main", home[2].jsonPrimitive.content)
                    socket.send("""[${home[0]},null,${home[2]},"jobs.snapshot",{"jobs":[]}]""")
                    assertEquals("jobs.snapshot", events.poll(3, TimeUnit.SECONDS))
                    assertTrue(client.sendChat("r", "hello"))
                    assertEquals("chat.send", next()[3].jsonPrimitive.content)
                    assertTrue(client.controlJob("pause", "j"))
                    assertEquals("pause", next()[4].jsonObject.str("action"))
                    assertTrue(epoch > previous)
                    previous = epoch
                    socket.send("""[${join[0]},null,${join[2]},"observation.request",${Envelope("observation.request","session","mac","phone").fields()}]""")
                    assertEquals("observation.request",events.poll(3,TimeUnit.SECONDS))
                    assertTrue(client.send("lease.acquire","mac",JsonObject(emptyMap())))
                    assertEquals("lease.acquire",next()[4].jsonObject.str("type"))
                    socket.close(1000,"test")
                }
            } finally { client.close() }
        }
    }
}
