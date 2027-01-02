package com.loki.companion.ui

import androidx.compose.runtime.*
import com.loki.companion.protocol.str
import kotlinx.serialization.Serializable
import com.loki.companion.transport.ChatImage
import kotlinx.serialization.json.*

@Serializable internal data class Outgoing(val thread: String, val id: String, val text: String, val local: Boolean = false, val error: String? = null,
                                      val attachments: List<ChatImage> = emptyList())
@Serializable internal data class Watermark(val local: Boolean, val sequence: Long, val active: Set<String>,
                                            val finished: Set<String>, val unread: Boolean = false)
@Serializable internal data class ChatLine(val id: String, val sequence: Long, val user: Boolean, val text: String, val status: String, val timestamp: Long? = null)
private val previewSpace = Regex("""[\s\p{Z}\u0085]+""")
private val separator = Regex(":?-{2,}:?")
private val previewPrefix = Regex("""^(?:#{1,6}|>|[-*+])\s+""")
private val previewLink = Regex("""!?\[([^]]*)]\([^)]*\)""")

internal fun singleLinePreview(text: String): String {
    val plain = text.lineSequence().map { it.trim() }.filterNot { it.startsWith("```") || it.startsWith("~~~") }
        .joinToString(" ") { line ->
            val stripped = previewPrefix.replace(line, "").replace("**", "").replace("`", "")
                .replace(previewLink, "$1")
            if ('|' in stripped) stripped.split('|').map { it.trim() }
                .filterNot { it.isBlank() || separator.matches(it) }.joinToString(" · ")
            else stripped
        }
    return previewSpace.replace(plain, " ").trim()
}

internal enum class PreviewState { WAITING, FAILED, THINKING, MESSAGE, EMPTY }

internal fun previewState(text: String, last: ChatLine?, pending: Outgoing?) = when {
    pending?.error != null -> PreviewState.FAILED
    pending != null -> PreviewState.WAITING
    text.isNotBlank() -> PreviewState.MESSAGE
    last != null && !last.user && last.status == "running" -> PreviewState.THINKING
    last?.status == "failed" -> PreviewState.FAILED
    last != null -> PreviewState.WAITING
    else -> PreviewState.EMPTY
}

@Serializable internal data class Bot(val id: String, val title: String, val preview: String, val updatedAt: Long, val local: Boolean, val model: String? = null)
@Serializable internal data class Timeline(val lines: List<ChatLine>, val jobs: List<Session.HomeJob>)

/** The Mac is authoritative. Only explicitly shared IDs may accept history or send a queued request. */
internal class Inbox {
    var synced by mutableStateOf(false)
        private set
    var bots by mutableStateOf(listOf<Bot>())
        private set
    val timelines = mutableStateMapOf<String, Timeline>()
    var watermarks by mutableStateOf(mapOf<String, Watermark>())
        private set
    private val pages = mutableMapOf<String, MutableMap<Int, List<ChatLine>>>()
    private val lastPage = mutableMapOf<String, Int>()
    val photos = mutableStateMapOf<String, List<ChatImage>>()
    // History may only echo the request UUID. Keep a bounded, in-memory copy of recent images.
    private val sent = linkedMapOf<String, Outgoing>()
    fun images(thread: String, id: String) = sent[id]?.takeIf { it.thread == thread }?.attachments.orEmpty()
    val drafts = mutableStateMapOf<String, String>()
    var selected by mutableStateOf<String?>(null)
    var pending by mutableStateOf(listOf<Outgoing>())
        private set
    private val ready = mutableSetOf<String>()
    private val inFlight = mutableSetOf<String>()

    fun active(bot: Bot) = activeTasks(timelines[bot.id]?.jobs.orEmpty())

    fun disconnected() {
        synced = false
        ready.clear()
        inFlight.clear()
        lastPage.clear()
        pages.clear()
    }

    fun clear() {
        disconnected()
        selected = null
        bots = emptyList()
        timelines.clear()
        drafts.clear()
        photos.clear()
        sent.clear()
        watermarks = emptyMap()
        pending = emptyList()
    }

    fun read(id: String) {
        val mark = watermarks[id] ?: return
        if (mark.unread) watermarks = watermarks + (id to mark.copy(unread = false))
    }

    fun hydrate(history: History) {
        bots = history.bots
        timelines.putAll(history.timelines)
    }

    fun restore(queue: List<Outgoing>, saved: Map<String, Watermark> = emptyMap()) {
        watermarks = saved
        pending = queue.distinctBy { it.id }
    }

    fun queue(item: Outgoing): Boolean {
        if (bots.none { it.id == item.thread && it.local == item.local } ||
            (item.text.isBlank() && item.attachments.isEmpty()) || item.attachments.size > 4 ||
            (pending + item).sumOf { message -> message.attachments.sumOf { it.data_base64.length } } > 8 * 1024 * 1024 || item.text.toByteArray().size > 65536 ||
            pending.size >= 100 || pending.any { it.id == item.id }) return false
        pending += item
        return true
    }

    fun retry(id: String) {
        pending = pending.map { if (it.id == id) it.copy(error = null) else it }
        inFlight.remove(id)
    }

    fun discard(id: String) {
        pending = pending.filterNot { it.id == id }
        inFlight.remove(id)
    }

    fun flush(send: (Outgoing) -> Boolean) {
        for (item in pending) {
            if (item.thread !in ready || item.error != null || item.id in inFlight) continue
            if (!send(item)) break
            inFlight += item.id
        }
    }

    /** A snapshot only alerts for completions after this pairing’s durable watermark. */
    fun apply(event: String, data: JsonObject): String? {
        if (event == "bots.snapshot") {
            val list = (data["bots"] as? JsonArray ?: return null).mapNotNull { entry ->
                val row = entry as? JsonObject ?: return@mapNotNull null
                val id = row.str("thread_id")?.lowercase() ?: return@mapNotNull null
                Bot(id, row.str("title").orEmpty(), row.str("preview").orEmpty(),
                    row.str("updated_at_ms")?.toLongOrNull() ?: 0L, row.str("local") == "true",
                    row.str("model") ?: row.str("model_name"))
            }.distinctBy { it.id }.sortedByDescending { it.updatedAt }
            val scopes = list.associate { it.id to it.local }
            val ids = scopes.keys - bots.filter { scopes[it.id] != it.local }.map { it.id }.toSet()
            timelines.keys.filterNot(ids::contains).forEach { timelines.remove(it) }
            photos.keys.filterNot(ids::contains).forEach { photos.remove(it) }
            sent.values.removeAll { it.thread !in ids }
            drafts.keys.filterNot(ids::contains).forEach { drafts.remove(it) }
            watermarks = watermarks.filter { (id, mark) -> id in ids && mark.local == scopes[id] }
            lastPage.keys.retainAll(ids)
            pages.keys.retainAll(ids)
            ready.retainAll(ids)
            pending = pending.filter { it.thread in ids && it.local == scopes[it.thread] }
            inFlight.retainAll(pending.map { it.id }.toSet())
            if (selected !in ids) selected = null
            bots = list
            synced = true
            return null
        }
        if (event == "chat.failed") {
            val id = data.str("request_id")?.lowercase() ?: return null
            inFlight.remove(id)
            pending = pending.map {
                if (it.id == id) it.copy(error = data.str("text").orEmpty()) else it
            }
            return null
        }
        // Some hosts emit progress between history updates. Never infer
        // ownership from the open conversation for an unscoped job.
        if (event == "jobs.event" || event == "jobs.snapshot") {
            if (!synced) return null
            val records = if (event == "jobs.event") listOf(data)
                else (data["jobs"] as? JsonArray ?: return null).filterIsInstance<JsonObject>()
            val scope = data.str("thread_id")?.lowercase()
            if (event == "jobs.snapshot" && scope in ready) {
                val thread = requireNotNull(scope)
                val old = timelines[thread] ?: return null
                timelines[thread] = old.copy(jobs = emptyList())
            }
            for (row in records) {
                val thread = row.str("thread_id")?.lowercase() ?: scope ?: continue
                if (thread !in ready || (scope != null && scope != thread)) continue
                val timeline = timelines[thread] ?: continue
                val jobId = row.str("job_id") ?: continue
                val old = timeline.jobs.find { it.id == jobId }
                val job = Session.HomeJob(jobId, row.str("title") ?: old?.title ?: continue,
                    row.str("status") ?: old?.status ?: continue, row.str("message") ?: old?.message)
                timelines[thread] = timeline.copy(jobs = timeline.jobs.filterNot { it.id == jobId } + job)
            }
            return null
        }
        if (event != "history.snapshot" && event != "history.update") return null
        val id = data.str("thread_id")?.lowercase() ?: return null
        if (!synced || bots.none { it.id == id }) return null
        val snapshot = event == "history.snapshot"
        val old = timelines[id]
        val rows = (data["messages"] as? JsonArray).orEmpty().mapNotNull { entry ->
            val row = entry as? JsonObject ?: return@mapNotNull null
            val role = row.str("role")
            if (role != "assistant" && role != "user") return@mapNotNull null
            ChatLine(row.str("id")?.lowercase() ?: return@mapNotNull null,
                row.str("sequence")?.toLongOrNull() ?: return@mapNotNull null,
                role == "user", row.str("text").orEmpty(), row.str("status") ?: "completed",
                (row.str("created_at_ms") ?: row.str("timestamp_ms"))?.toLongOrNull())
        }
        val all = if (snapshot) {
            val page = data.str("page")?.toIntOrNull() ?: 0
            if (page !in 0..100000) return null
            ready.remove(id)
            val batch = pages.getOrPut(id) { mutableMapOf() }
            batch[page] = rows
            if (data.str("last") != "false") lastPage[id] = page
            val end = lastPage[id] ?: return null
            if (batch.size != end + 1 || (0..end).any { it !in batch }) return null
            lastPage.remove(id)
            pages.remove(id)
            ready.add(id)
            (0..end).flatMap { batch.getValue(it) }.associateBy { it.id }
        } else {
            if (id !in ready) return null
            val merged = old?.lines.orEmpty().associateByTo(linkedMapOf()) { it.id }
            for (row in rows) merged[row.id] = row
            for (removed in (data["removed"] as? JsonArray).orEmpty()) {
                merged.remove((removed as? JsonPrimitive)?.contentOrNull?.lowercase())
            }
            merged
        }
        val jobs = (data["jobs"] as? JsonArray)?.mapNotNull { entry ->
            val row = entry as? JsonObject ?: return@mapNotNull null
            Session.HomeJob(row.str("job_id") ?: return@mapNotNull null, row.str("title").orEmpty(),
                row.str("status").orEmpty(), row.str("message"))
        }?.distinctBy { it.id } ?: if (snapshot) emptyList() else old?.jobs.orEmpty()
        val timeline = Timeline(all.values.sortedBy { it.sequence }, jobs)
        timelines[id] = timeline
        pending.filter { it.thread == id && all[it.id]?.user == true && it.attachments.isNotEmpty() }
            .forEach { sent[it.id] = it }
        while (sent.values.sumOf { it.attachments.size } > 24) sent.remove(sent.keys.first())
        pending = pending.filterNot { it.thread == id && all[it.id]?.user == true }
        inFlight.removeAll(all.keys)
        val mark = watermarks[id]
        val finished = jobs.filter { it.status in listOf("completed", "succeeded", "failed") }.map { it.id }.toSet()
        val incoming = mark != null && (rowsForAlert(snapshot, timeline, rows).any {
            !it.user && it.status == "completed" && it.text.isNotBlank() &&
                (it.sequence > mark.sequence || it.id in mark.active)
        } || finished.any { it !in mark.finished })
        val next = Watermark(
            bots.first { it.id == id }.local,
            maxOf(mark?.sequence ?: -1L, timeline.lines.lastOrNull()?.sequence ?: -1L),
            timeline.lines.filter { it.status == "running" }.map { it.id }.toSet(),
            finished, incoming || mark?.unread == true)
        if (mark != next) watermarks = watermarks + (id to next)
        return id.takeIf { incoming }
    }

    private fun rowsForAlert(snapshot: Boolean, timeline: Timeline, rows: List<ChatLine>) =
        if (snapshot) timeline.lines else rows
}
