package com.loki.companion.execution

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.SystemClock
import com.loki.companion.observation.Bounds
import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import kotlin.coroutines.resume

data class InjectedGesture(val actionId: String, val generation: Long, val startedAtMs: Long,
                           val expectedEndMs: Long, val bounds: Bounds)

class GestureExecutor {
    @Volatile private var active: InjectedGesture? = null
    fun ambiguous(generation: Long): Boolean {
        val g = active ?: return false
        return generation == g.generation && SystemClock.elapsedRealtime() in g.startedAtMs..g.expectedEndMs
    }

    suspend fun perform(service: AccessibilityService, c: Command, valid: () -> Boolean): Receipt {
        val a = c.action
        val x = requireNotNull(a.x)
        val y = requireNotNull(a.y)
        val swipe = a.kind == "pointer.swipe"
        val ex = if (swipe) requireNotNull(a.end_x) else x
        val ey = if (swipe) requireNotNull(a.end_y) else y
        val path = Path().apply { moveTo(x.toFloat(), y.toFloat()); if (swipe) lineTo(ex.toFloat(), ey.toFloat()) }
        val duration = if (swipe) 400L else 60L
        val gesture = GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0, duration)).build()
        val start = SystemClock.elapsedRealtime()
        val injected = InjectedGesture(c.action_id, c.generation, start, start + duration,
            Bounds(minOf(x,ex), minOf(y,ey), maxOf(x,ex)+1, maxOf(y,ey)+1))
        active = injected
        try {
            return withTimeout(duration + 2000) {
                suspendCancellableCoroutine { cont ->
                    val callback = object : AccessibilityService.GestureResultCallback() {
                        override fun onCompleted(g: GestureDescription) {
                            cont.resume(Receipt(c.action_id, c.generation, Status.executed, Effect.dispatched))
                        }
                        override fun onCancelled(g: GestureDescription) {
                            cont.resume(Receipt(c.action_id, c.generation, Status.cancelled, Effect.unknown))
                        }
                    }
                    if (!valid() || !service.dispatchGesture(gesture, callback, null))
                        cont.resume(Receipt(c.action_id, c.generation, Status.rejected))
                }
            }
        } finally { if (active === injected) active = null }
    }
}
