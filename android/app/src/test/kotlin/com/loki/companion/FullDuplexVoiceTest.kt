package com.loki.companion

import com.loki.companion.voice.*
import com.loki.companion.protocol.*
import com.loki.companion.transport.*
import kotlinx.serialization.json.*
import okhttp3.*
import okhttp3.mockwebserver.*
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class FullDuplexVoiceTest {
    @Test fun onsetRequiresConsecutiveFramesAndRejectsEcho() {
        val vad = LocalAndroidVad()
        assertFalse(vad.process(.03f, false, 0f))
        assertTrue(vad.process(.03f, false, 0f))
        repeat(12) { assertFalse(vad.process(.144f, true, .1f)) }
        repeat(3) { assertFalse(vad.process(.15f, true, .1f)) }
        assertFalse(vad.process(0f, true, 0f))
        repeat(3) { assertFalse(vad.process(.15f, true, .1f)) }
        assertTrue(vad.process(.15f, true, .1f))
        assertFalse(vad.process(.15f, true, .1f))
    }

    @Test fun circularBufferRetainsLast250msInOrder() {
        val ring = RingPcmBuffer()
        repeat(60) { n -> ring.append(ByteArray(320) { n.toByte() }) }
        assertArrayEquals(ByteArray(8000) { (35 + it / 320).toByte() }, ring.take())
        assertEquals(0, ring.take().size)
    }

    @Test fun cutAtFourthFrameUsesRenderedItemAndRejectsOldGeneration() {
        val dsp = DuplexProcessor()
        dsp.cursor.written("first", 2400, .03f)
        dsp.cursor.written("second", 2400, .03f)
        dsp.cursor.written("queued", 4800, .03f)
        var cutAt = 0
        var result: Interruption? = null
        for (frame in 1..4) {
            dsp.cursor.advance(2400L + frame * 240)
            result = dsp.capture(ByteArray(320), .1f) {
                cutAt = frame * 10
                dsp.cursor.advance(3408)
            }
        }
        assertTrue(cutAt in 40 until 50)
        assertEquals("second", result!!.itemId)
        assertEquals(42, result.audioEndMs)
        assertEquals(1280, result.preBufferPcm.size)
        assertFalse(dsp.accepts(0))
        assertTrue(dsp.accepts(1))
        assertFalse(dsp.cursor.playing)
        assertEquals(0, dsp.outgoing(byteArrayOf())!!.size)
    }

    @Test fun continuousPlaybackStreamsOlderAudioAndFlushesTailOnce() {
        val dsp = DuplexProcessor()
        dsp.cursor.written("item", 24000, .1f)
        dsp.cursor.advance(0)
        val frames = (1..50).map { index -> ByteArray(320) { index.toByte() } }
        val received = java.io.ByteArrayOutputStream()
        frames.forEach { frame ->
            dsp.outgoing(frame)?.let { received.write(it) }
            assertNull(dsp.capture(frame, .01f) { fail() })
        }
        assertEquals(8000, received.size())
        dsp.cursor.advance(24000)
        received.write(dsp.outgoing(byteArrayOf())!!)
        assertArrayEquals(ByteArray(16000) { (1 + it / 320).toByte() }, received.toByteArray())
    }

    @Test fun signedPcmIsLittleEndian() {
        assertEquals(.5f, rms(byteArrayOf(0, 64, 0, -64)), .0001f)
        assertEquals(1f, rms(byteArrayOf(0, -128)), .0001f)
    }

    @Test fun voiceUsesJoinedHomeChannelAndOnlyCurrentSession() {
        MockWebServer().use { server ->
            val events = LinkedBlockingQueue<String>()
            val frames = LinkedBlockingQueue<JsonArray>()
            server.enqueue(MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val f = wire.parseToJsonElement(text).jsonArray
                    val event = f[3].jsonPrimitive.content
                    if (event == "phx_join") {
                        webSocket.send("""[${f[0]},${f[1]},${f[2]},"phx_reply",{"status":"ok","response":{}}]""")
                        if (f[2].jsonPrimitive.content == "homelab:main")
                            webSocket.send("""[${f[0]},null,${f[2]},"jobs.snapshot",{"jobs":[]}]""")
                    }
                    if (event.startsWith("voice.")) frames.add(f)
                    if (event == "voice.start") {
                        for (id in listOf("stale", "current"))
                            webSocket.send("""[${f[0]},null,${f[2]},"voice.state",{"voice_session_id":"$id","phase":"listening"}]""")
                    }
                }
            }))
            val pair = Pairing("token", "session", Peer("mac", "Desktop", "mac_desktop"))
            val client = HubChannelClient(PairingClient(server.url("/").toString()), pair, "phone", {
                DeviceHello("Android", Capabilities(true), 0, Display(1, 1, 1f, 1), connection_epoch = it)
            }, {}, { _, _ -> })
            try {
                client.enableHomeLab { event, _ -> events.add(event) }
                client.connect()
                assertEquals("jobs.snapshot", events.poll(3, TimeUnit.SECONDS))
                assertTrue(client.startVoice("current", "thread") { _, p -> events.add(p.str("voice_session_id")!!) })
                assertEquals("current", events.poll(3, TimeUnit.SECONDS))
                assertTrue(client.sendVoice("current", "voice.audio", buildJsonObject {
                    put("sample_rate", 16000)
                    put("pcm16_base64", "AAA=")
                }))
                client.stopVoice("current")
                for (event in listOf("voice.start", "voice.audio", "voice.stop")) {
                    val f = requireNotNull(frames.poll(3, TimeUnit.SECONDS))
                    assertEquals("homelab:main", f[2].jsonPrimitive.content)
                    assertEquals(event, f[3].jsonPrimitive.content)
                    assertEquals("current", f[4].jsonObject.str("voice_session_id"))
                }
                assertFalse(client.sendVoice("current", "voice.audio", buildJsonObject {}))
            } finally { client.close() }
        }
    }
}
