package com.loki.companion

import com.loki.companion.protocol.*
import com.loki.companion.ui.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class ConversationControlTest {
    @Test fun overlappingChatsAreUpdatedByRequestWithoutReplacingHistory() {
        val chat = Conversation()
        chat.sent("a", "first")
        chat.sent("b", "second")
        chat.receive("unknown", "chat.delta", "wrong")
        chat.receive("b", "chat.final", "B")
        chat.receive("a", "chat.delta", "A")
        chat.receive("a", "chat.delta", "AX")
        chat.receive("a", "chat.final", "AX🚀")
        chat.receive("a", "chat.delta", "late")
        assertEquals(listOf("AX🚀", "B"), chat.turns.map { it.reply })
        assertTrue(chat.turns.none { it.pending })
        chat.clear()
        chat.receive("b", "chat.final", "late")
        assertTrue(chat.turns.isEmpty())
    }

    @Test fun interruptionKeepsPartialAnswers() {
        val chat = Conversation()
        chat.sent("a", "first")
        chat.receive("a", "chat.delta", "partial")
        chat.sent("b", "second")
        chat.timeout("b")
        chat.interrupt()
        assertTrue(chat.turns.all { it.interrupted && !it.pending })
        assertEquals("partial", chat.turns.first().reply)
    }

    private val lease = Lease("first", Long.MAX_VALUE, "phone")
    private val snapshot = RemoteSnapshot("obs", 1, listOf(RemoteNode("n", "AXButton")))
    private val click = Action("ax.click", "n")

    @Test fun denialClearsAccessAndRetainsSpecificReasonThroughPreemption() {
        val mac = MacControl()
        mac.observe()
        mac.granted(lease)
        mac.observed(snapshot)
        mac.reset("permission_denied")
        mac.reset("permission_revoked")
        mac.observed(snapshot)
        assertNull(mac.snapshot)
        assertNull(mac.lease)
        assertEquals("permission_denied", mac.status)
        mac.observe()
        mac.granted(lease.copy(lease_id = "new"))
        mac.observed(snapshot)
        assertEquals("new", mac.begin(click)?.lease_id)
    }

    @Test fun successfulClickConsumesTargetAndIgnoresUnrelatedReceipts() {
        val mac = MacControl()
        mac.observe()
        mac.granted(lease)
        mac.observed(snapshot)
        val command = requireNotNull(mac.begin(click))
        assertNull(mac.begin(click))
        fun result(id: String) = buildJsonObject { put("status", "executed"); put("action_id", id) }
        mac.receipt(result("unrelated"))
        assertNotNull(mac.snapshot)
        mac.receipt(result(command.action_id))
        assertNull(mac.snapshot)
        assertNull(mac.begin(click))
        assertEquals("executed", mac.status)
    }

    @Test fun holdBlocksRequestsCommandsAndLateRepliesUntilFreshObservation() {
        val mac = MacControl()
        assertTrue(mac.observe())
        assertTrue(mac.granted(lease))
        mac.observed(snapshot)
        val command = requireNotNull(mac.begin(click))
        mac.pause()
        assertTrue(mac.held)
        assertFalse(mac.observe())
        assertFalse(mac.granted(lease))
        mac.observed(snapshot)
        mac.receipt(buildJsonObject { put("action_id", command.action_id); put("status", "executed") })
        mac.reset("lease_expired")
        assertEquals("held", mac.status)
        assertNull(mac.lease)
        assertNull(mac.snapshot)
        assertNull(mac.begin(click))
        mac.resume()
        assertFalse(mac.granted(lease))
        assertNull(mac.begin(click))
        assertTrue(mac.observe())
        assertTrue(mac.granted(lease.copy(lease_id = "new")))
        mac.observed(snapshot)
        assertEquals("new", mac.begin(click)?.lease_id)
    }

    @Test fun expiredLeaseRejectsAndClearsTarget() {
        val mac = MacControl()
        mac.observe()
        mac.granted(lease.copy(expires_at_ms = 0))
        mac.observed(snapshot)
        assertNull(mac.begin(click))
        assertNull(mac.snapshot)
        assertNull(mac.lease)
    }
}
