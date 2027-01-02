package com.loki.companion

import com.loki.companion.observation.*
import com.loki.companion.protocol.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger

class Node(override val label: String = "", override val clickable: Boolean = false,
           override val editable: Boolean = false, override val password: Boolean = false,
           override val bounds: Bounds = Bounds(0,0,10,10), val children: List<Node> = emptyList()) : AxNodeSnapshot {
    override val role = "view"
    override val childCount get() = children.size
    override fun child(index: Int) = children[index]
}

class AxTreeExtractorTest {
    private val extractor = AxTreeExtractor()

    @Test fun foldsContainersPreservingChildrenAndStableIds() {
        val root = Node(children = listOf(Node(children = listOf(Node("汉字"), Node(clickable = true)))))
        val tree = extractor.extract(root)
        assertEquals(listOf("n1", "n2"), tree.targets.keys.toList())
        assertEquals(tree.snapshot, extractor.extract(root).snapshot)
        assertEquals(64, tree.snapshot.hash.length)
        assertEquals("汉字", tree.snapshot.nodes.first().label)
    }
    @Test fun rawLimit() {
        val tree = extractor.extract(Node(children = List(2200) { Node() }))
        assertEquals(2000, tree.raw.size)
        assertTrue(tree.snapshot.truncated)
    }
    @Test fun depthLimit() {
        val deep = (1..60).fold(Node("leaf")) { n,_ -> Node(children = listOf(n)) }
        val tree = extractor.extract(deep)
        assertEquals(49, tree.raw.size)
        assertTrue(tree.snapshot.truncated)
    }
    @Test fun nodeAndUtf8Budgets() {
        for (label in listOf("a", "汉😀".repeat(100))) {
            val snapshot = extractor.extract(Node(children = List(130) { Node(label) })).snapshot
            assertTrue(snapshot.truncated)
            assertTrue(snapshot.nodes.size in 1..120)
            assertTrue(snapshot.fields().toString().toByteArray().size <= 16384)
        }
    }
    @Test fun secretsStayLocal() {
        val tree = extractor.extract(Node(children = listOf(Node("hunter", password = true), Node("验证码 123456"),
            Node("OTP 4567"), Node("abcd", editable = true))))
        val encoded = tree.snapshot.fields().toString()
        listOf("hunter","123456","4567","abcd").forEach { assertFalse(encoded.contains(it)) }
        assertEquals("hunter", tree.targets["n1"]!!.source.label)
    }
    @Test fun emptyIsSuccessfulButMissingIsError() {
        val tree = extractor.extract(Node())
        assertTrue(tree.snapshot.nodes.isEmpty())
        assertFalse(tree.snapshot.degraded)
        assertThrows(ServiceUnavailable::class.java) { extractor.extract(null) }
    }
    @Test fun timedOutReadersShareOneStuckCall() = runBlocking {
        val reads = AtomicInteger()
        val latch = CountDownLatch(1)
        val gate = ReadGate(100) { reads.incrementAndGet(); latch.await() }
        try {
            val results = List(5) { async { runCatching { gate.get() }.exceptionOrNull() } }.awaitAll()
            assertTrue(results.all { it is TimeoutCancellationException })
            assertEquals(1, reads.get())
        } finally { latch.countDown() }
    }
}
