package com.loki.companion

import com.loki.companion.ui.*
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LocalCacheTest {
    @get:Rule val folder = TemporaryFolder()
    private val bot = Bot("a", "Alice", "hello", 1, false)
    private val active = Session.HomeJob("job", "Build", "running")
    private val lines = (1L..90).map { ChatLine("$it", it, true, "hello", "completed") }
    private val history = History("owner", listOf(bot), mapOf("a" to Timeline(lines, listOf(active, active.copy(status = "completed")))))

    @Test fun recentHistoryIsDisplayOnlyUntilSnapshot() {
        LocalCache(folder.root).save(history)
        val saved = requireNotNull(LocalCache(folder.root).load())
        assertEquals("owner", saved.owner)
        val inbox = Inbox().apply { hydrate(saved) }
        assertEquals(listOf(bot), inbox.bots)
        assertEquals(Timeline(lines.takeLast(80), listOf(active)), inbox.timelines["a"])
        assertFalse(inbox.synced)
        assertTrue(inbox.queue(Outgoing("a", "pending", "hello")))
        inbox.flush { fail("cached data must not authorize a send"); true }
        inbox.apply("bots.snapshot", Json.parseToJsonElement("""{"bots":[{"thread_id":"a"}]}""").jsonObject)
        assertEquals(80, inbox.timelines["a"]!!.lines.size)
        inbox.apply("history.snapshot", Json.parseToJsonElement("""{"thread_id":"a","messages":[]}""").jsonObject)
        assertEquals(emptyList<ChatLine>(), inbox.timelines["a"]!!.lines)
    }

    @Test fun revokeClearsCacheAndTruncatedJsonIsIgnored() {
        val cache = LocalCache(folder.root)
        assertNull(cache.load())
        cache.save(history)
        folder.root.listFiles()!!.single().writeText("{")
        assertNull(cache.load())
        cache.save(history)
        cache.clear()
        assertNull(cache.load())
        assertTrue(folder.root.listFiles()!!.isEmpty())
    }

    @Test fun hydrateMultipleConversations() {
        val bots = List(10) { bot.copy(id = "bot-$it") }
        val timeline = Timeline(lines.map { it.copy(text = "a".repeat(256)) }, listOf(active))
        val cache = LocalCache(folder.root)
        cache.save(History("owner", bots, bots.associate { it.id to timeline }))
        val timings = List(15) {
            val inbox = Inbox()
            val elapsed = kotlin.system.measureNanoTime { inbox.hydrate(requireNotNull(cache.load())) }
            assertEquals(bots, inbox.bots)
            assertEquals(800, inbox.timelines.values.sumOf { it.lines.size })
            elapsed / 1_000_000.0
        }
        println("Host JVM history read + hydration (ms), first=${timings.first()}, median=${timings.sorted()[7]}")
    }
}
