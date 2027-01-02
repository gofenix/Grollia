package com.loki.companion.execution

import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

enum class State { IDLE, RUNNING, SOFT_HELD, HUMAN_HELD, REPLANNING, STOPPED }

class AndroidExecutionArbiter(private val now: () -> Long = System::currentTimeMillis) {
    @Volatile var generation = 0L
        private set
    @Volatile var state = State.IDLE
        private set
    private var lease: Lease? = null
    private var active: Job? = null
    private val queue = Mutex()
    private val receipts = mutableMapOf<String, Pair<Command, Receipt>>()

    @Synchronized fun acquire(value: Lease): Boolean {
        if (value.expires_at_ms <= now() || state !in listOf(State.IDLE, State.REPLANNING, State.RUNNING)) return false
        if (lease?.lease_id != value.lease_id && active != null) return false
        lease = value
        return true
    }

    @Synchronized fun preempt(reason: Reason): Long {
        generation++
        lease = null
        active?.cancel()
        state = when {
            reason == Reason.explicit_stop || state == State.STOPPED -> State.STOPPED
            reason == Reason.human_takeover || state == State.HUMAN_HELD -> State.HUMAN_HELD
            reason == Reason.voice_soft_hold -> State.SOFT_HELD
            else -> State.REPLANNING
        }
        return generation
    }

    @Synchronized fun resume() { if (state != State.RUNNING) state = State.REPLANNING }
    @Synchronized fun expire(id: String): Boolean {
        if (lease?.lease_id != id || lease!!.expires_at_ms > now()) return false
        preempt(Reason.lease_expired)
        return true
    }

    @Synchronized fun valid(c: Command) = generation == c.generation &&
        lease?.lease_id == c.lease_id && lease!!.expires_at_ms > now() && state == State.RUNNING

    // Only commands serialize. Stop never waits for IO, confirmation, or the command mutex.
    suspend fun execute(c: Command, work: suspend () -> Receipt): Receipt = queue.withLock {
        supervisorScope {
            val task = async(start = CoroutineStart.LAZY) { work() }
            val early = synchronized(this@AndroidExecutionArbiter) {
                val cached = receipts[c.action_id]
                when {
                    cached != null -> if (cached.first == c) cached.second else Receipt(c.action_id, generation, Status.rejected)
                    c.generation != generation -> Receipt(c.action_id, generation, Status.stale_generation)
                    lease?.lease_id != c.lease_id || lease!!.expires_at_ms <= now() ||
                        state !in listOf(State.IDLE, State.REPLANNING) -> Receipt(c.action_id, generation, Status.rejected)
                    else -> { active = task; state = State.RUNNING; null }
                }
            }
            if (early != null) {
                task.cancel()
                return@supervisorScope early
            }
            val result = try { task.await() } catch (_: Exception) {
                Receipt(c.action_id, generation, Status.outcome_unknown, Effect.unknown)
            }
            synchronized(this@AndroidExecutionArbiter) {
                active = null
                if (state == State.RUNNING) state = State.IDLE
                receipts[c.action_id] = c to result
            }
            result
        }
    }
}
