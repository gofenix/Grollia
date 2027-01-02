package com.loki.companion

import com.loki.companion.execution.*
import org.junit.Assert.*
import org.junit.Test

class TextInputExecutorTest {
    private val executor = TextInputExecutor()
    @Test fun unicodeRoundTrip() {
        var field = ""
        assertEquals(TextResult.verified, executor.write("你好 👩🏽‍💻", { field = it; true }, { field }))
    }
    @Test fun onlyExplicitRejectionFallsBack() {
        var count = 0
        val fallback: (String) -> TextResult = { count++; TextResult.verified }
        assertEquals(TextResult.accepted_unverified, executor.write("a", { true }, { null }, fallback))
        assertEquals(TextResult.unknown, executor.write("a", { error("binder") }, { null }, fallback))
        assertEquals(TextResult.unknown, executor.write("a", { true }, { error("read") }, fallback))
        assertEquals(0, count)
        assertEquals(TextResult.verified, executor.write("a", { false }, { null }, fallback))
        assertEquals(1, count)
    }
}
