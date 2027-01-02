package com.loki.companion.ui

import androidx.compose.runtime.*
import com.loki.companion.protocol.*
import kotlinx.serialization.json.JsonObject

/** A target belongs to one Mac lease and is consumed by one action. */
internal class MacControl {
    var snapshot by mutableStateOf<RemoteSnapshot?>(null)
        private set
    var status by mutableStateOf("")
        private set
    @Volatile var lease: Lease? = null
        private set
    @Volatile var generation = 0L
    private var actionId by mutableStateOf<String?>(null)
    val active get() = actionId != null

    var held by mutableStateOf(false)
        private set

    @Synchronized fun pause() {
        reset("held")
        held = true
    }

    @Synchronized fun resume() {
        if (!held) return
        held = false
        reset("")
    }

    @Synchronized fun granted(value: Lease): Boolean {
        if (held || status != "observing") return false
        // A fresh lease has its own Mac executor and generation sequence.
        if (value.lease_id != lease?.lease_id) generation = 0
        lease = value
        snapshot = null
        actionId = null
        status = "observing"
        return true
    }

    @Synchronized fun reset(reason: String) {
        if (held) return
        if (reason != "permission_revoked" || lease != null || status.isBlank()) status = reason
        lease = null
        snapshot = null
        actionId = null
    }

    @Synchronized fun observe(): Boolean {
        if (held) return false
        snapshot = null
        actionId = null
        status = "observing"
        return true
    }

    @Synchronized fun observed(value: RemoteSnapshot) {
        if (held || lease == null || value.generation < generation || actionId != null) return
        generation = value.generation
        snapshot = value
        status = ""
    }

    @Synchronized fun begin(action: Action): Command? {
        if (held) return null
        val tree = snapshot ?: return null
        val access = lease ?: return null
        if (access.expires_at_ms <= System.currentTimeMillis()) {
            reset("lease_expired")
            return null
        }
        if (actionId != null) return null
        val id = uuid()
        actionId = id
        status = "sending"
        return Command(id, tree.generation, access.lease_id, tree.observation_id, action)
    }

    @Synchronized fun receipt(payload: JsonObject) {
        if (held || actionId == null || actionId != payload.str("action_id")) return
        val outcome = payload.str("status")
        status = if (outcome == "executed") outcome else payload.str("reason") ?: outcome.orEmpty()
        if (outcome != "confirmation_required") {
            snapshot = null
            actionId = null
        }
    }
}
