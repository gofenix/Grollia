package com.loki.companion

import com.loki.companion.protocol.*
import com.loki.companion.transport.*
import com.loki.companion.voice.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import okhttp3.*
import okhttp3.mockwebserver.*
import org.junit.Assert.*
import org.junit.Test
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class VoiceChannelTest {
    private class Fixture : java.io.Closeable {
        private val server = MockWebServer()
        private val frames = LinkedBlockingQueue<JsonArray>()
        private val events = LinkedBlockingQueue<String>()
        val statuses = LinkedBlockingQueue<String>()
        val client: HubChannelClient
        lateinit var socket: WebSocket
        lateinit var join: JsonElement

        init {
            server.enqueue(MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val f = wire.parseToJsonElement(text).jsonArray
                    if (f[3].jsonPrimitive.content == "phx_join") {
                        webSocket.send("""[${f[0]},${f[1]},${f[2]},"phx_reply",{"status":"ok"}]""")
                        if (f[2].jsonPrimitive.content == "homelab:main") {
                            socket = webSocket
                            join = f[0]
                            sync()
                        }
                    } else if (f[2].jsonPrimitive.content == "homelab:main") frames.add(f)
                }
            }))
            val pair = Pairing("token", "session", Peer("mac", "Desktop", "mac_desktop"))
            client = HubChannelClient(PairingClient(server.url("/").toString()), pair, "phone", {
                DeviceHello("Android", Capabilities(true), 0, Display(1, 1, 1f, 1), connection_epoch = it)
            }, { statuses.add(it) }, { _, _ -> })
            client.enableHomeLab { event, _ -> events.add(event) }
            client.connect()
            awaitSync()
            statuses.clear()
        }

        fun sync() = socket.send("""[$join,null,"homelab:main","bots.snapshot",{"bots":[]}]""")
        fun awaitSync() = assertEquals("bots.snapshot", events.poll(3, TimeUnit.SECONDS))
        fun reply(frame: JsonArray, status: String) =
            socket.send("""[$join,${frame[1]},"homelab:main","phx_reply",{"status":"$status"}]""")
        fun transcript(id: String) =
            socket.send("""[$join,null,"homelab:main","voice.transcript",{"request_id":"$id","text":"你好"}]""")
        fun next(event: String) = requireNotNull(frames.poll(3, TimeUnit.SECONDS)).also {
            assertEquals(event, it[3].jsonPrimitive.content)
        }

        override fun close() {
            client.close()
            server.close()
        }
    }

    @Test fun lateAndDuplicateVoiceRepliesNeverPoisonStatus() {
        Fixture().use { f ->
            val client = f.client
            assertTrue(client.startVoice("call", "thread") { _, _ -> })
            val start = f.next("voice.start")
            assertTrue(client.sendVoice("call", "voice.audio", buildJsonObject {
                put("sample_rate", 16000)
                put("pcm16_base64", "AAA=")
            }))
            val audio = f.next("voice.audio")
            assertTrue(client.sendVoice("call", "voice.barge_in", bargePayload(Interruption(null, 0, byteArrayOf()))))
            val cut = f.next("voice.barge_in")
            assertFalse("pre_buffer_base64" in cut[4].jsonObject)
            assertEquals("AQI=", bargePayload(Interruption("a", 20, byteArrayOf(1, 2))).str("pre_buffer_base64"))
            client.stopVoice("call")
            val stop = f.next("voice.stop")
            for (frame in listOf(audio, start, cut, audio, stop)) f.reply(frame, "error")
            f.sync()
            f.awaitSync()
            assertEquals(listOf("Connected"), f.statuses.toList())
            f.reply(stop, "ok")
            f.statuses.poll()
            assertEquals("Connected", f.statuses.poll(3, TimeUnit.SECONDS))
        }
    }

    @Test fun chunksCommitAndTranscriptMatchCurrentRequest() = runBlocking {
        Fixture().use { f ->
            val client = f.client
            val current = requireNotNull(client.beginTranscription("req"))
            assertFalse(client.transcribeChunk("stale", 0, byteArrayOf(1, 2)))
            assertFalse(client.transcribeChunk("req", 0, ByteArray(32002)))
            for ((seq, size) in listOf(32000, 320).withIndex()) {
                val pcm = ByteArray(size) { it.toByte() }
                assertTrue(client.transcribeChunk("req", seq, pcm))
                val chunk = f.next("voice.transcribe_chunk")
                val payload = chunk[4].jsonObject
                assertEquals(setOf("request_id", "sample_rate", "seq", "pcm16_base64"), payload.keys)
                assertEquals("req", payload.str("request_id"))
                assertEquals("16000", payload.str("sample_rate"))
                assertEquals(seq.toString(), payload.str("seq"))
                assertArrayEquals(pcm, Base64.getDecoder().decode(payload.str("pcm16_base64")))
                f.reply(chunk, "ok")
            }
            assertTrue(client.commitTranscription("req"))
            val commit = f.next("voice.transcribe_commit")
            assertEquals("""{"request_id":"req","sample_rate":16000}""", commit[4].toString())
            f.reply(commit, "ok")
            f.transcript("stale")
            f.sync()
            f.awaitSync()
            assertFalse(current.isCompleted)
            f.transcript("req")
            assertEquals("你好", withTimeout(3000) { current.await() }.str("text"))
        }
    }

    @Test fun cancelAndFailureAreRequestScoped() = runBlocking {
        Fixture().use { f ->
            val first = requireNotNull(f.client.beginTranscription("a"))
            f.client.cancelTranscription("a")
            assertTrue(first.isCompleted)
            val cancel = f.next("voice.transcribe_cancel")
            assertEquals("a", cancel[4].jsonObject.str("request_id"))
            val second = requireNotNull(f.client.beginTranscription("b"))
            f.reply(cancel, "error")
            f.transcript("a")
            f.sync()
            f.awaitSync()
            assertFalse(second.isCompleted)
            assertTrue(f.client.commitTranscription("b"))
            f.reply(f.next("voice.transcribe_commit"), "error")
            assertNotNull(withTimeout(3000) { second.await() }.str("error"))
            assertFalse(f.statuses.contains("Home Lab request failed"))
        }
    }
}
