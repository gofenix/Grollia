package com.loki.companion

import com.loki.companion.protocol.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class DeviceProtocolTest {
    private val fixtures = java.io.File(requireNotNull(System.getProperty("loki.fixtures")))
    private fun fixture(name: String) = wire.parseToJsonElement(
        fixtures.resolve("$name.json").readText()).jsonObject

    @Test fun canonicalFixtures() {
        val files = requireNotNull(fixtures.listFiles()).filter { it.extension == "json" }
        assertTrue(files.isNotEmpty())
        for (file in files) {
            val payload = fixture(file.nameWithoutExtension)
            if (file.name.startsWith("invalid_")) {
                assertThrows(file.name, IllegalArgumentException::class.java) { payload.validatedEnvelope() }
            } else payload.validatedEnvelope()
        }
    }
    @Test fun helloMatchesSharedContractAndDeclaresLimitations() {
        val p = fixture("device_hello_android")
        val hello = wire.decodeFromJsonElement<DeviceHello>(p)
        assertEquals("android_phone", hello.device_kind)
        assertEquals("best_effort", hello.capabilities.human_takeover)
        assertEquals(listOf("ax_set_text"), hello.capabilities.unicode_input)
        assertEquals(Capabilities(true), hello.capabilities)
        assertEquals("best_effort", hello.fields().getValue("capabilities").jsonObject.str("human_takeover"))
    }
    @Test fun macHelloWithOnlyDisplayEpochIsValidAndStillRequiresEnvelope() {
        val mac = JsonObject((fixture("device_hello_android") - "name") + mapOf(
            "device_kind" to JsonPrimitive("mac_desktop"),
            "display" to buildJsonObject { put("display_epoch", 0) }
        ))
        assertEquals("device.hello", mac.validatedEnvelope().type)
        for (key in listOf("display", "capabilities", "device_kind", "session_id", "connection_epoch")) {
            assertThrows(IllegalArgumentException::class.java) { JsonObject(mac - key).validatedEnvelope() }
        }
        val invalid = JsonObject(mac + ("display" to buildJsonObject { put("width", 0) }))
        assertThrows(IllegalArgumentException::class.java) { invalid.validatedEnvelope() }
    }

    @Test fun commandsAndReceiptsRoundTrip() {
        for (name in listOf("device_command_click", "device_command_set_text", "action_receipt_executed")) {
            val p = fixture(name)
            val e = wire.decodeFromJsonElement<Envelope>(p)
            val payload = if (name.startsWith("device")) wire.decodeFromJsonElement<Command>(p).fields()
                else wire.decodeFromJsonElement<Receipt>(p).fields()
            assertEquals(p, JsonObject(e.fields() + payload))
        }
    }
    @Test fun observationAndPreemptFixtures() {
        val tree = wire.decodeFromJsonElement<RemoteSnapshot>(fixture("observation_snapshot"))
        val delta = wire.decodeFromJsonElement<Delta>(fixture("observation_delta"))
        assertEquals(tree.observation_id, delta.base_observation_id)
        assertEquals(tree.nodes.single().id, delta.changed.single().id)
        assertEquals(Reason.human_takeover, wire.decodeFromJsonElement<Reason>(
            fixture("device_preempt_human_takeover").getValue("reason")))
    }
}
