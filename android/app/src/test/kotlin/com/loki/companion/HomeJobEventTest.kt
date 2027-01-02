package com.loki.companion

import com.loki.companion.ui.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class HomeJobEventTest {
    private fun Inbox.feed(name: String, data: String) = apply(name, Json.parseToJsonElement(data).jsonObject)
    private fun Inbox.catalog(local: Boolean = false) =
        feed("bots.snapshot", """{"bots":[{"thread_id":"a","title":"A","local":$local},{"thread_id":"b","title":"B"}]}""")
    private fun Inbox.page(thread: String = "a", messages: String = "", jobs: String = "",
                           page: Int = 0, last: Boolean = true, update: Boolean = false) =
        feed(if (update) "history.update" else "history.snapshot",
            """{"thread_id":"$thread","page":$page,"last":$last,"messages":[$messages],"jobs":[$jobs]}""")
    private fun line(id: String, seq: Int, status: String = "completed", role: String = "assistant") =
        """{"id":"$id","sequence":$seq,"text":"$id","status":"$status","role":"$role"}"""
    private fun job(status: String) = """{"job_id":"j","title":"Travel","status":"$status","message":"Check train"}"""

    @Test fun finishedJobsStayOnlyInHistoryAndActiveJobsAreCompact() {
        val finished = listOf("completed", "succeeded", "failed", "cancelled", "canceled").map {
            Session.HomeJob(it, "Historical task", it, "Finished result")
        }
        assertTrue(activeTasks(finished).isEmpty())
        val active = listOf("running", "queued", "waiting", "paused").map {
            Session.HomeJob(it, "Active task", it)
        }
        assertEquals(active, activeTasks(finished + active))
        assertEquals("running", activeTasks(finished + active.first()).single().id)
    }

    @Test fun multiLinePreviewDoesNotAlterTheMessage() {
        val line = ChatLine("m", 1, false, "\n\n  Amber\t \u00a0ready.\r\n\u2028下一行 🚢  ", "completed")
        assertEquals("Amber ready. 下一行 🚢", singleLinePreview(line.text))
        assertEquals("", singleLinePreview("\n\t\u3000"))
        assertTrue(line.text.startsWith("\n\n  Amber"))
    }

    @Test fun tableAndCodePreviewRemovesMarkup() {
        val rich = "| Boat | Departure |\n|---|:---:|\n| **Juniper** | `10am` |\n> Fair winds.\n```python\nx = 1\n```"
        assertEquals("Boat · Departure Juniper · 10am Fair winds. x = 1", singleLinePreview(rich))
        assertEquals("Boat · Departure · Juniper", singleLinePreview("| Boat | Departure | |---|---| | Juniper |"))
    }

    @Test fun previewDistinguishesPendingAndRunningFromEmpty() {
        val last = ChatLine("m", 1, false, "", "running")
        assertEquals(PreviewState.THINKING, previewState("", last, null))
        assertEquals(PreviewState.WAITING, previewState("old", last, Outgoing("a", "x", "hello")))
        assertEquals(PreviewState.EMPTY, previewState("", null, null))
        assertEquals(PreviewState.MESSAGE, previewState("partial", last, null))
    }

    @Test fun jobsAreScopedAndCompletionNotifiesOnce() {
        val inbox = Inbox()
        inbox.catalog()
        inbox.page(jobs = job("running"))
        inbox.page("b")
        assertEquals("a", inbox.page(jobs = job("completed"), update = true))
        assertEquals(null, inbox.page(jobs = job("completed"), update = true))
        assertEquals("Check train", inbox.timelines["a"]!!.jobs.single().message)
        assertTrue(inbox.timelines["b"]!!.jobs.isEmpty())
        inbox.page()
        assertTrue(inbox.timelines["a"]!!.jobs.isEmpty())
    }

    @Test fun scopedJobEventsUpdateOnlyTheOwningBot() {
        val inbox = Inbox()
        inbox.catalog()
        inbox.page(jobs = job("running"))
        inbox.page("b")
        inbox.feed("jobs.event", """{"thread_id":"a","job_id":"j","status":"paused"}""")
        val active = inbox.active(inbox.bots.first { it.id == "a" }).single()
        assertEquals("paused", active.status)
        assertEquals("Travel", active.title)
        inbox.feed("jobs.event", job("running"))
        assertEquals(active, inbox.timelines.getValue("a").jobs.single())
        assertTrue(inbox.timelines.getValue("b").jobs.isEmpty())
        inbox.feed("jobs.snapshot", """{"thread_id":"a","jobs":[]}""")
        assertTrue(inbox.timelines.getValue("a").jobs.isEmpty())
    }

    @Test fun reorderMultiPageAndRestartWithCatchupDoNotNotifyForOldHistory() {
        val inbox = Inbox()
        inbox.catalog()
        inbox.page(messages = line("one", 1), page = 1)
        assertNull(inbox.timelines["a"])
        assertNull(inbox.page(messages = line("zero", 0), last = false))
        assertEquals(listOf("zero", "one"), inbox.timelines["a"]!!.lines.map { it.id })
        val restored = Inbox()
        restored.restore(emptyList(), inbox.watermarks)
        restored.catalog()
        assertNull(restored.page(messages = line("zero", 0) + "," + line("one", 1)))
        restored.disconnected()
        restored.catalog()
        assertEquals("a", restored.page(messages = line("three", 3)))
        assertTrue(restored.watermarks.getValue("a").unread)
        restored.read("a")
        assertNull(restored.page(messages = line("three", 3)))
        assertFalse(restored.watermarks.getValue("a").unread)
    }

    @Test fun outboxReplaysOnlyUnconfirmedIDsAndRejectsWrongScope() {
        val inbox = Inbox()
        inbox.catalog()
        assertFalse(inbox.queue(Outgoing("a", "x", "local", true)))
        assertTrue(inbox.queue(Outgoing("a", "x", "first")))
        assertTrue(inbox.queue(Outgoing("a", "y", "second")))
        val sent = mutableListOf<String>()
        fun drain() = inbox.flush { sent.add(it.id) }
        drain()
        assertTrue(sent.isEmpty())
        inbox.page()
        drain()
        drain()
        assertEquals(listOf("x", "y"), sent)
        inbox.disconnected()
        inbox.catalog()
        inbox.page(messages = line("X", 1, role = "user"))
        drain()
        assertEquals(listOf("x", "y", "y"), sent)
        inbox.feed("chat.failed", """{"request_id":"y","text":"offline"}""")
        drain()
        assertEquals(3, sent.size)
        inbox.retry("y")
        drain()
        assertEquals(4, sent.size)
        inbox.drafts["a"] = "draft"
        inbox.selected = "a"
        inbox.catalog(true)
        assertNull(inbox.selected)
        assertTrue(inbox.pending.isEmpty())
        assertTrue(inbox.drafts.isEmpty())
        assertTrue(inbox.timelines.isEmpty())
        assertTrue(inbox.watermarks.isEmpty())
    }

    @Test fun interleavedRepliesAndLiveDeletionAreIdempotent() {
        val inbox = Inbox()
        inbox.catalog()
        inbox.page(messages = line("reply1", 2, "running") + "," + line("reply2", 4, "running"))
        assertEquals("a", inbox.page(messages = line("reply2", 4), update = true))
        assertEquals("a", inbox.page(messages = line("reply1", 2), update = true))
        assertNull(inbox.page(messages = line("reply1", 2), update = true))
        assertEquals(listOf("reply1","reply2"), inbox.timelines["a"]!!.lines.map { it.id })
        inbox.feed("history.update", """{"thread_id":"a","removed":["reply2"]}""")
        assertEquals("reply1", inbox.timelines["a"]!!.lines.single().id)
        inbox.feed("bots.snapshot", """{"bots":[]}""")
        inbox.page(messages = line("unexpected", 1))
        assertTrue(inbox.timelines.isEmpty())
    }
}
