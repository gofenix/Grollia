package com.loki.companion.observation

import kotlinx.coroutines.*
import kotlinx.serialization.*
import kotlinx.serialization.json.Json
import java.security.MessageDigest

@Serializable
data class Bounds(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    fun contains(x: Int, y: Int) = x in left until right && y in top until bottom
    fun distance(other: Bounds) = kotlin.math.hypot(
        maxOf(0, left - other.right, other.left - right).toDouble(),
        maxOf(0, top - other.bottom, other.top - bottom).toDouble()
    )
}

interface AxNodeSnapshot {
    val role: String
    val label: String
    val bounds: Bounds
    val clickable: Boolean get() = false
    val editable: Boolean get() = false
    val password: Boolean get() = false
    val scrollable: Boolean get() = false
    val focusable: Boolean get() = false
    val enabled: Boolean get() = true
    val visible: Boolean get() = true
    val resource: String get() = ""
    val childCount: Int
    fun child(index: Int): AxNodeSnapshot?
}

@Serializable
data class AxNode(
    val id: String, val role: String, val label: String, val bounds: List<Int>, val enabled: Boolean,
    val clickable: Boolean, val editable: Boolean, val scrollable: Boolean,
    @SerialName("target_fingerprint") val fingerprint: String
)

@Serializable
data class Snapshot(
    val app: String, val nodes: List<AxNode>, @SerialName("sha256") val hash: String,
    val truncated: Boolean, val degraded: Boolean
)

// These references and unredacted strings never enter serialization.
class LocalNode(val source: AxNodeSnapshot, val parent: LocalNode?, val sensitive: Boolean) {
    val context = source.label + " " + source.resource
    fun ancestors() = generateSequence(this) { it.parent }
}
data class Tree(val snapshot: Snapshot, val targets: Map<String, LocalNode>, val raw: List<LocalNode>, val incomplete: Boolean)
class ServiceUnavailable : IllegalStateException("Accessibility service or active window unavailable")

fun digest(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
    .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }

class AxTreeExtractor {
    private val secret = Regex("password|passcode|pin.?code|otp|verification.?code|one.time|验证码|密码|口令|银行卡|信用卡|cvv|cvc|\\b[0-9]{4,8}\\b", RegexOption.IGNORE_CASE)

    fun extract(root: AxNodeSnapshot?, app: String = ""): Tree {
        root ?: throw ServiceUnavailable()
        val raw = mutableListOf<LocalNode>()
        var truncated = false
        var visited = 0
        fun visit(node: AxNodeSnapshot, parent: LocalNode?, depth: Int) {
            val local = LocalNode(node, parent, parent?.sensitive == true || node.password ||
                secret.containsMatchIn(node.resource + " " + node.label))
            raw += local
            for (i in 0 until node.childCount) {
                if (depth >= 48 || visited >= 2000) {
                    truncated = true
                    break
                }
                visited++
                node.child(i)?.let { visit(it, local, depth + 1) }
            }
        }
        visited++
        visit(root, null, 0)
        val incomplete = truncated
        val nodes = mutableListOf<AxNode>()
        val targets = linkedMapOf<String, LocalNode>()
        val name = app.take(256)
        // Reserve the final hash and the longer boolean representation before adding nodes.
        // Leave room for the v1 envelope, device identifiers, and display metrics.
        var bytes = 1536 + Json.encodeToString(Snapshot(name, nodes, "0".repeat(64), false, false)).toByteArray().size
        val secrets = raw.filter { it.sensitive }
        val protectedText = secrets.map { it.source.label }.filter { it.isNotBlank() }.toSet()
        for (local in raw) {
            val n = local.source
            if (!n.visible || !(n.clickable || n.editable || n.focusable || n.scrollable || n.label.isNotBlank())) continue
            if (nodes.size >= 120) { truncated = true; break }
            val hidden = local.sensitive || n.label in protectedText ||
                (n.editable && secrets.any { it.parent === local.parent || it.source.bounds.distance(n.bounds) <= 96 })
            val id = "n${nodes.size + 1}"
            val label = if (hidden) "[redacted]" else n.label
            val fingerprint = digest(listOf(name, n.resource, n.role, label, n.bounds, n.clickable, n.editable).toString())
            val item = AxNode(id, n.role, label, n.bounds.run { listOf(left, top, right, bottom) }, n.enabled, n.clickable, n.editable, n.scrollable, fingerprint)
            bytes += Json.encodeToString(item).toByteArray().size + if (nodes.isEmpty()) 0 else 1
            if (bytes > 16 * 1024) { truncated = true; break }
            targets[id] = local
            nodes += item
        }
        val hash = digest(name + Json.encodeToString(nodes))
        return Tree(Snapshot(name, nodes, hash, truncated, false), targets, raw, incomplete)
    }
}

// A timed-out caller never cancels the shared read or queues another Binder call behind it.
class ReadGate<T>(private val timeout: Long = 2000, private val read: () -> T) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var pending: Deferred<T>? = null
    suspend fun get(fresh: Boolean = false): T = withTimeout(timeout) {
        val previous = synchronized(this@ReadGate) { pending }
        if (fresh && previous != null && !previous.isCompleted) previous.join()
        synchronized(this@ReadGate) {
            pending?.takeUnless { it.isCompleted } ?: scope.async { read() }.also { pending = it }
        }.await()
    }
}
