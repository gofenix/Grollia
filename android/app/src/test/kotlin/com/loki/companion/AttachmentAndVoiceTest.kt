package com.loki.companion

import com.loki.companion.protocol.wire
import com.loki.companion.transport.*
import com.loki.companion.ui.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class AttachmentAndVoiceTest {
    @Test fun jpegBudgetReducesResolutionWithoutChangingQuality() {
        assertEquals(640 to 1280, dimensions(2400, 4800))
        assertEquals(320 to 240, dimensions(320, 240))
        val edges = mutableListOf<Int>()
        budgetImage(4000, 3000) { w, h, quality ->
            edges += w
            assertEquals(w * 3 / 4, h)
            assertEquals(78, quality)
            ByteArray(if (edges.size == 1) 600 * 1024 else 599 * 1024)
        }
        assertEquals(listOf(1280, 960), edges)
    }

    @Test fun imageOnlyWireAndOutboxRoundTrip() {
        val bytes = ByteArray(4096) { it.toByte() }
        val image = budgetImage(3200, 2400) { w, h, _ ->
            assertEquals(1280 to 960, w to h)
            bytes
        }
        val payload = chatPayload("req", "", "t", false, listOf(image))
        val photo = payload.getValue("attachments").jsonArray.single().jsonObject
        assertEquals("image/jpeg", photo.getValue("mime").jsonPrimitive.content)
        assertArrayEquals(bytes, java.util.Base64.getDecoder().decode(photo.getValue("data_base64").jsonPrimitive.content))
        assertFalse("attachments" in chatPayload("req", "Hi", "t", false, emptyList()))
        val inbox = Inbox()
        inbox.apply("bots.snapshot", wire.parseToJsonElement("""{"bots":[{"thread_id":"t"}]}""").jsonObject)
        val msg = Outgoing("t", "req", "", attachments = listOf(image))
        assertFalse(inbox.queue(msg.copy(attachments = List(5) { image })))
        assertTrue(inbox.queue(msg))
        assertEquals(msg, wire.decodeFromString<Outgoing>(wire.encodeToString(inbox.pending.single())))
        inbox.apply("history.snapshot", wire.parseToJsonElement(
            """{"thread_id":"t","messages":[{"role":"user","id":"req","sequence":1,"text":""}]}""").jsonObject)
        assertTrue(inbox.pending.isEmpty())
        assertEquals(listOf(image), inbox.images("t", "req"))
    }

    @Test fun micAndSendImmediatelyStopSpeech() {
        var stops = 0
        val voice = VoiceController { stops++ }
        voice.begin()
        assertTrue(voice.listening)
        assertEquals(1, stops)
        voice.transcript = "hello"
        voice.interrupt()
        assertEquals(2, stops)
        assertFalse(voice.listening)
        assertEquals("", voice.transcript)
    }
}
