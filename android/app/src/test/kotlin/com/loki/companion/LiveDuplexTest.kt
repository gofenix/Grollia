package com.loki.companion

import com.loki.companion.execution.*
import com.loki.companion.observation.*
import com.loki.companion.protocol.*
import com.loki.companion.safety.*
import com.loki.companion.transport.*
import com.loki.companion.voice.Interruption
import com.loki.companion.voice.bargePayload
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.*
import org.junit.Test
import org.junit.Assume.assumeNotNull
import java.io.File

class LiveDuplexTest {
    @Test fun liveDuplex() {
        val path = System.getenv("LOKI_E2E_DIR")
        assumeNotNull(path)
        runBlocking { withTimeout(60000) { exercise(File(path!!)) } }
    }

    private suspend fun exercise(root: File) {
        fun log(message: String) = File(root, "android.log").appendText("$message\n")
        fun signal(name: String) = File(root, name).writeText("")
        suspend fun await(name: String): String {
            val file = File(root, name)
            while (!file.exists()) delay(50)
            return file.readText()
        }
        val api = PairingClient(System.getenv("LOKI_E2E_URL")!!)
        val code = await("code")
        val pair = api.claim(code, "android", "Android")
        check(pair.paired_with.device_id == "mac")
        check(runCatching { api.claim(code, "other", "Other") }.exceptionOrNull()?.message == "Hub HTTP 401")
        log("Android pair/claim device:session:${pair.session_id}, reuse HTTP 401")
        val events = Channel<JsonObject>(Channel.UNLIMITED)
        val arbiter = AndroidExecutionArbiter()
        val display = Display(1080, 1920, 2f, 1)
        val client = HubChannelClient(api, pair, "android", {
            DeviceHello("Android", Capabilities(true), arbiter.generation, display, connection_epoch = it)
        }, { log(it) }, { _, data -> events.trySend(data) })
        val home = Channel<Pair<String, JsonObject>>(Channel.UNLIMITED)
        client.enableHomeLab { event, data -> home.trySend(event to data) }
        suspend fun next(type: String): JsonObject {
            val data = withTimeout(15000) { events.receive() }
            log("received ${data.str("type")} ${data.str("status").orEmpty()} ${data.str("effect").orEmpty()}")
            check(data.str("type") == type)
            return data
        }
        fun send(type: String, data: JsonObject) = check(client.send(type, "mac", data))
        var field = "Input"
        var clicks = 0
        fun tree(amount: Int) = AxTreeExtractor().extract(Node(children = listOf(
            Node(field, editable = true), Node("Next", true, bounds = Bounds(0,300,100,350)),
            Node("确认支付 ¥$amount.00", true, bounds = Bounds(0,600,100,650)))))
        val guard = PointRiskGuard(2f)
        try {
            client.connect()
            check(next("device.hello").str("device_kind") == "mac_desktop")
            check(home.receive().first == "jobs.snapshot")
            check(client.sendChat("r", "hello"))
            check(home.receive() == ("chat.delta" to buildJsonObject { put("request_id","r"); put("text","hi") }))
            check(home.receive().first == "chat.final")
            check(client.controlJob("pause", "job"))
            check(home.receive().second.str("status") == "paused")
            log("Home Lab snapshot, chat stream and pause event received")
            val phases = Channel<String>(Channel.UNLIMITED)
            check(client.startVoice("call", await("thread")) { event, data ->
                if (event == "voice.state") phases.trySend(data.str("phase").orEmpty())
            })
            check(phases.receive() == "connecting")
            check(phases.receive() == "listening")
            check(client.sendVoice("call", "voice.barge_in", bargePayload(Interruption(null, 0, byteArrayOf()))))
            check(phases.receive() == "held")
            client.stopVoice("call")
            val cancelledDictation = requireNotNull(client.beginTranscription("cancel"))
            check(client.transcribeChunk("cancel", 0, byteArrayOf(0, 0)))
            client.cancelTranscription("cancel")
            check(cancelledDictation.await().str("error") != null)
            val result = requireNotNull(client.beginTranscription("dictation"))
            check(client.transcribeChunk("dictation", 0, ByteArray(32000) { 1 }))
            check(client.transcribeChunk("dictation", 1, byteArrayOf(2, 3)))
            check(client.commitTranscription("dictation"))
            check(result.await() == buildJsonObject { put("request_id", "dictation"); put("text", "你好") })
            val empty = requireNotNull(client.beginTranscription("empty"))
            check(client.commitTranscription("empty"))
            val failure = empty.await()
            check(failure.str("text") == "" && !failure.str("error").isNullOrBlank())
            log("Home Lab voice states, empty barge-in, dictation success and error received")
            signal("ready")
            check(arbiter.acquire(wire.decodeFromJsonElement(next("lease.granted"))))
            repeat(3) {
                next("observation.request")
                val tree = tree(99)
                val oid = uuid()
                send("observation.snapshot", buildJsonObject {
                    tree.snapshot.fields().forEach { (k,v) -> put(k,v) }
                    put("display", display.fields()); put("observation_id", oid); put("generation", arbiter.generation)
                })
                val command = wire.decodeFromJsonElement<Command>(next("device.command"))
                check(command.observation_id == oid)
                val receipt = arbiter.execute(command) {
                    val id = requireNotNull(command.action.node_id)
                    val target = tree.targets.getValue(id)
                    val assessment = guard.assess(tree, target)
                    check(arbiter.valid(command))
                    if (assessment.risk == Risk.money) {
                        val request = Confirmation(command.action_id, command.generation, assessment, Long.MAX_VALUE)
                        val changed = tree(199)
                        check(!request.valid(command.action_id, arbiter.generation,
                            guard.assess(changed, changed.targets.getValue(id)), System.currentTimeMillis()))
                        log("¥99 → ¥199 invalidated confirmation, no dispatch")
                        Receipt(command.action_id, arbiter.generation, Status.confirmation_required)
                    } else {
                        check(assessment.risk == Risk.navigation)
                        when (command.action.kind) {
                            "ax.set_text" -> {
                                check(target.source.editable)
                                check(TextInputExecutor().write(command.action.text!!, { field = it; true },
                                    { field }) == TextResult.verified && field == "你好世界🚀")
                                log("verified input $field")
                            }
                            "ax.click" -> {
                                check(target.source.clickable && target.source.label == "Next")
                                clicks++
                                check(clicks == 1)
                            }
                            else -> error("unexpected action")
                        }
                        Receipt(command.action_id, arbiter.generation, Status.executed, Effect.verified)
                    }
                }
                send("action.receipt", receipt.fields())
                if (receipt.status == Status.confirmation_required) {
                    send("action.receipt", receipt.copy(status = Status.stale_observation).fields())
                }
            }
            check(clicks == 1 && field == "你好世界🚀")
            suspend fun acquire(): Lease {
                send("lease.acquire", buildJsonObject {})
                return wire.decodeFromJsonElement(next("lease.granted"))
            }
            val lease = acquire()
            suspend fun click(label: String, expected: Status): Command {
                send("observation.request", buildJsonObject { put("lease_id", lease.lease_id) })
                val snapshot = wire.decodeFromJsonElement<RemoteSnapshot>(next("observation.snapshot"))
                val node = snapshot.nodes.single { it.label == label }
                val command = Command(uuid(), snapshot.generation, lease.lease_id, snapshot.observation_id,
                    Action("ax.click", node.id))
                send("device.command", command.fields())
                val receipt = wire.decodeFromJsonElement<Receipt>(next("action.receipt"))
                check(receipt.action_id == command.action_id && receipt.status == expected)
                check(receipt.effect == if (expected == Status.executed) Effect.dispatched else Effect.not_dispatched)
                return command
            }
            val prior = click("OK", Status.executed)
            signal("clicked")
            await("sensitive")
            val sensitive = click("发送", Status.confirmation_required)
            val cancelled = wire.decodeFromJsonElement<Receipt>(next("action.receipt"))
            check(cancelled.action_id == sensitive.action_id && cancelled.status == Status.cancelled &&
                cancelled.effect == Effect.not_dispatched)
            signal("takeover")
            check(next("device.preempt").str("reason") == "human_takeover")
            // The Hub revoked the old lease. Reacquire routing rights but keep the stale plan.
            val delayed = prior.copy(action_id = uuid(), lease_id = acquire().lease_id)
            send("device.command", delayed.fields())
            val stale = wire.decodeFromJsonElement<Receipt>(next("action.receipt"))
            check(stale.action_id == delayed.action_id && stale.status == Status.stale_generation &&
                stale.generation > prior.generation && stale.effect == Effect.not_dispatched)
            signal("done")
        } finally { client.close() }
    }
}
