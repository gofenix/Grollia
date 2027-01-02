package com.loki.companion.execution

import android.accessibilityservice.AccessibilityService
import android.os.Bundle
import android.os.SystemClock
import android.view.accessibility.AccessibilityNodeInfo.*
import com.loki.companion.accessibility.*
import com.loki.companion.observation.*
import com.loki.companion.protocol.*
import com.loki.companion.safety.*
import kotlinx.coroutines.*

class CommandExecutor(private val arbiter: AndroidExecutionArbiter, val gestures: GestureExecutor) {
    private fun resolve(tree: Tree, a: Action): LocalNode? = when (a.kind) {
        "pointer.tap", "pointer.swipe" -> tree.raw.lastOrNull {
            it.source.visible && it.source.bounds.contains(a.x ?: -1, a.y ?: -1)
        }
        "system.back", "app.open", "key.press" -> tree.raw.firstOrNull()
        else -> tree.targets[a.node_id]
    }

    suspend fun run(service: LokiAccessibilityService, c: Command, observedHash: String?,
                    confirm: suspend (Confirmation) -> Boolean, leaseValid: suspend () -> Boolean): Receipt {
        fun result(s: Status, e: Effect = Effect.not_dispatched) = Receipt(c.action_id, c.generation, s, e)
        val a = c.action
        val guard = PointRiskGuard(service.resources.displayMetrics.density)
        var tree = service.gate.get(true)
        if (observedHash != tree.snapshot.hash) return result(Status.stale_observation)
        var target = resolve(tree, a) ?: return result(Status.rejected)
        if (!target.source.enabled) return result(Status.rejected)
        val global = a.kind in listOf("system.back", "key.press", "app.open")
        if (!global) {
            if (tree.incomplete) return result(Status.risk_blocked)
            if (a.kind.startsWith("pointer.") && (tree.snapshot.nodes.isEmpty() ||
                (a.kind == "pointer.swipe" && tree.raw.any { it.sensitive }))) return result(Status.risk_blocked)
            val assessment = guard.assess(tree, target)
            if (assessment.risk == Risk.security) return result(Status.risk_blocked)
            if (assessment.risk != Risk.navigation) {
                val request = Confirmation(c.action_id, c.generation, assessment, SystemClock.elapsedRealtime() + 20_000)
                if (!confirm(request)) return result(Status.cancelled)
                if (!leaseValid()) return result(Status.rejected)
                tree = service.gate.get(true)
                target = resolve(tree, a) ?: return result(Status.stale_observation)
                if (tree.incomplete || !request.valid(c.action_id, arbiter.generation, guard.assess(tree, target), SystemClock.elapsedRealtime()))
                    return result(Status.stale_observation)
            }
        }
        currentCoroutineContext().ensureActive()
        if (!arbiter.valid(c)) return result(Status.cancelled)
        val node = (target.source as AndroidNode).info
        val accepted = when (a.kind) {
            "ax.click" -> {
                val button = target.ancestors().firstOrNull { it.source.clickable } ?: return result(Status.rejected)
                (button.source as AndroidNode).info.performAction(ACTION_CLICK)
            }
            "ax.focus" -> node.performAction(ACTION_FOCUS)
            "ax.scroll" -> node.performAction(if ((a.delta ?: 1) > 0) ACTION_SCROLL_FORWARD else ACTION_SCROLL_BACKWARD)
            "ax.set_text" -> {
                if (!node.isEditable) return result(Status.rejected)
                val outcome = TextInputExecutor().write(a.text ?: return result(Status.rejected), {
                    node.performAction(ACTION_SET_TEXT, Bundle().apply { putCharSequence(ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, it) })
                }, { if (node.refresh()) node.text?.toString() else null })
                return when (outcome) {
                    TextResult.verified -> result(Status.executed, Effect.verified)
                    TextResult.rejected -> result(Status.rejected)
                    TextResult.accepted_unverified -> result(Status.executed, Effect.dispatched)
                    TextResult.unknown -> result(Status.outcome_unknown, Effect.unknown)
                }
            }
            "pointer.tap", "pointer.swipe" -> return gestures.perform(service, c) { arbiter.valid(c) }
            "system.back" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            "key.press" -> when (a.key?.lowercase()) {
                "back" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
                "home" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
                "recents" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_RECENTS)
                else -> false
            }
            "app.open" -> {
                val app = a.app_id ?: return result(Status.rejected)
                val intent = service.packageManager.getLaunchIntentForPackage(app) ?: return result(Status.rejected)
                if (!arbiter.valid(c)) return result(Status.cancelled)
                service.startActivity(intent)
                true
            }
            else -> false
        }
        return if (accepted) result(Status.executed, Effect.dispatched) else result(Status.rejected)
    }
}
