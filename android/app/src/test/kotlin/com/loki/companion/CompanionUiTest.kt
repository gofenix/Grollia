package com.loki.companion

import com.loki.companion.ui.*
import com.loki.companion.transport.PairingClient
import org.junit.Assert.*
import org.junit.Test

class CompanionUiTest {
    @Test fun appearanceRoundTripsAndDefaultsToObsidian() {
        assertTrue(Appearance.read(null).dark(false))
        assertTrue(Appearance.read("invalid").dark(false))
        for (mode in Appearance.entries) assertEquals(mode, Appearance.read(mode.name))
        assertFalse(Appearance.Light.dark(true))
        assertFalse(Appearance.System.dark(false))
        assertTrue(Appearance.System.dark(true))
    }

    @Test fun composerActionsFollowContentAndRetryUsesPrecedingPrompt() {
        assertFalse(showSend("  ", 0))
        assertTrue(showSend("", 1))
        assertTrue(showSend("你好", 0))
        val first = ChatLine("p", 1, true, "one", "completed")
        val second = first.copy(id = "q", sequence = 3, text = "two")
        val reply = ChatLine("a", 2, false, "ok", "completed")
        val messages = listOf(first, reply, second, reply.copy(id = "b", sequence = 4))
        assertEquals(first, previousPrompt(messages, 1))
        assertEquals(second, previousPrompt(messages, 3))
        assertNull(previousPrompt(messages, 0))
    }

    @Test fun connectionPillUsesSelectedEndpoint() {
        assertEquals("HTTPS", PairingClient("https://proxy.example.org").transportName())
        assertEquals("Tailscale", PairingClient("https://host.example.ts.net").transportName())
        assertEquals("LAN", PairingClient("https://192.168.1.2").transportName())
        assertEquals("LAN", PairingClient("http://mac.local:4000").transportName())
    }

    @Test fun multipleLanguagesAndOpenStreamingCardKeepCopyableIndentation() {
        val prefix = "```swift\nlet a = 1\n```\n\n```bash\n"
        val expected = ReplyBlock.Code("swift", "let a = 1")
        assertEquals(listOf(expected, ReplyBlock.Code("bash", "  echo hi", true)),
            parseReply(prefix + "  echo hi", true))
        assertEquals(listOf(expected, ReplyBlock.Code("bash", "  echo hi")),
            parseReply(prefix + "  echo hi\n```"))
    }
}
