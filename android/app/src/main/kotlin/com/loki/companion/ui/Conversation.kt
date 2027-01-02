package com.loki.companion.ui

import androidx.compose.runtime.mutableStateListOf

/** Only responses to a message sent in this pairing belong to the phone's transcript. */
class Conversation {
    data class Turn(
        val id: String, val prompt: String, val reply: String = "",
        val pending: Boolean = true, val interrupted: Boolean = false, val delayed: Boolean = false
    )
    private val history = mutableStateListOf<Turn>()
    val turns: List<Turn> get() = history

    fun sent(id: String, prompt: String) {
        history.add(Turn(id, prompt))
    }

    fun receive(id: String, event: String, text: String) {
        val index = history.indexOfLast { it.id == id && it.pending }
        if (index < 0) return
        val old = history[index]
        history[index] = old.copy(
            reply = if (event == "chat.failed") old.reply else text,
            pending = event == "chat.delta", interrupted = event == "chat.failed", delayed = false
        )
    }

    fun timeout(id: String) {
        val index = history.indexOfLast { it.id == id && it.pending && it.reply.isEmpty() }
        if (index >= 0) history[index] = history[index].copy(delayed = true)
    }

    fun interrupt() {
        history.indices.forEach { i ->
            if (history[i].pending) history[i] = history[i].copy(pending = false, interrupted = true)
        }
    }

    fun clear() = history.clear()
}
