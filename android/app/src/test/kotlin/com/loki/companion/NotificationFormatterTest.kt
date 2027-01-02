package com.loki.companion

import com.loki.companion.ui.notificationText
import org.junit.Assert.*
import org.junit.Test

class NotificationFormatterTest {
    @Test fun titleAndPreview() {
        assertEquals("Atlas" to "Hi there", notificationText(" Atlas ", "**Hi**\nthere", true))
        assertEquals("Loki" to "你收到了一条新消息", notificationText(null, null, true))
        assertEquals("🦊".repeat(120), notificationText("Pi", "🦊".repeat(121), true).second)
    }

    @Test fun privacyHidesContent() {
        assertEquals("Pi" to "你收到了一条新消息", notificationText("Pi", "secret", false))
    }
}
