package com.loki.companion.ui

import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

internal fun File.atomicWrite(bytes: ByteArray) {
    parentFile?.mkdirs()
    val tmp = File(parentFile, "$name.tmp")
    try {
        tmp.writeBytes(bytes)
        Files.move(tmp.toPath(), toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
    } finally {
        tmp.delete()
    }
}

/** Immutable display data only. Never infer sharing, online state or delivery readiness from disk. */
@Serializable internal data class History(val owner: String, val bots: List<Bot>, val timelines: Map<String, Timeline>)

internal class LocalCache(directory: File) {
    private val file = File(directory, "recent-v1.json")
    fun save(history: History) {
        val recent = history.timelines.mapValues { (_, timeline) ->
            Timeline(timeline.lines.takeLast(80), activeTasks(timeline.jobs))
        }
        file.atomicWrite(Json.encodeToString(history.copy(timelines = recent)).encodeToByteArray())
    }

    fun load(): History? = runCatching {
        if (!file.exists()) return null
        Json.decodeFromString<History>(file.readText()).also { history ->
            require(history.bots.distinctBy { it.id }.size == history.bots.size)
            require(history.timelines.values.all { it.lines.size <= 80 && it.lines.distinctBy(ChatLine::id).size == it.lines.size })
        }
    }.getOrNull()

    fun clear() {
        file.delete()
        File(file.parentFile, "${file.name}.tmp").delete()
    }
}
