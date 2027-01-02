package com.loki.companion

import com.loki.companion.execution.*
import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class AndroidExecutionArbiterTest {
    private var time = 1L
    private val lease = Lease("l",100,"mac")
    private val arbiter = AndroidExecutionArbiter { time }.apply { acquire(lease) }
    private val c = Command("a",0,"l","o",Action("ax.click","n1"))
    private val done = Receipt("a",0,Status.executed,Effect.dispatched)

    @Test fun takeoverRequiresResumeAndNewGeneration() = runBlocking {
        arbiter.preempt(Reason.human_takeover)
        assertEquals(Status.stale_generation, arbiter.execute(c) { error("stale") }.status)
        assertFalse(arbiter.acquire(lease))
        arbiter.preempt(Reason.connection_lost)
        assertEquals(State.HUMAN_HELD, arbiter.state)
        arbiter.resume()
        assertTrue(arbiter.acquire(lease))
        assertEquals(done.copy(generation = 2), arbiter.execute(c.copy(generation = 2)) { done.copy(generation = 2) })
    }
    @Test fun idempotentReplayAndConflict() = runBlocking {
        var calls = 0
        val results = List(8) { async { arbiter.execute(c) { calls++; yield(); done } } }.awaitAll()
        assertTrue(results.all { it == done })
        assertEquals(1, calls)
        val conflict = c.copy(action = Action("system.back"))
        assertEquals(Status.rejected, arbiter.execute(conflict) { done }.status)
    }
    @Test fun unknownNeverRetries() = runBlocking {
        val result = arbiter.execute(c) { error("Binder failed") }
        assertEquals(Status.outcome_unknown, result.status)
        assertEquals(result, arbiter.execute(c) { done })
    }
    @Test fun stopCancelsPendingWithoutWaitingForRead() = runBlocking {
        val entered = CompletableDeferred<Unit>()
        val task = async { arbiter.execute(c) { entered.complete(Unit); awaitCancellation() } }
        entered.await()
        assertEquals(1L, arbiter.preempt(Reason.explicit_stop))
        assertEquals(State.STOPPED, arbiter.state)
        assertEquals(Status.outcome_unknown, withTimeout(1000) { task.await() }.status)
    }
    @Test fun expiredLeaseRejected() = runBlocking {
        time = 100
        assertEquals(Status.rejected, arbiter.execute(c) { done }.status)
        assertTrue(arbiter.expire("l"))
        assertEquals(1L, arbiter.generation)
    }
}
