package com.loki.companion

import com.loki.companion.protocol.*
import com.loki.companion.ui.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class ConversationControlTest {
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
