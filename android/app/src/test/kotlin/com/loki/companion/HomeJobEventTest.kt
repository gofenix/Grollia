package com.loki.companion

import com.loki.companion.ui.Session
import kotlinx.serialization.json.*
import org.junit.Assert.assertEquals
import org.junit.Test

class HomeJobEventTest {
    @Test fun eventsUpdateInPlaceAndSnapshotReplacesList() {
        fun event(id: String, status: String) = buildJsonObject {
            put("job_id", id)
            put("title", "Task $id")
            put("status", status)
        }
        val empty = buildJsonObject { put("jobs", JsonArray(emptyList())) }
        try {
            Session.homeEvent("jobs.snapshot", buildJsonObject {
                put("jobs", JsonArray(listOf(event("a", "running"))))
            })
            Session.homeEvent("jobs.event", event("b", "queued"))
            repeat(2) { Session.homeEvent("jobs.event", event("a", "paused")) }
            Session.homeEvent("jobs.event", buildJsonObject { put("job_id", "b") })
            assertEquals(listOf(Session.HomeJob("a", "Task a", "paused"),
                Session.HomeJob("b", "Task b", "queued")), Session.jobs)
        } finally {
            Session.homeEvent("jobs.snapshot", empty)
        }
        assertEquals(emptyList<Session.HomeJob>(), Session.jobs)
    }
}
