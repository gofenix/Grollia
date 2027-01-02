package com.loki.companion.accessibility

import android.accessibilityservice.AccessibilityService
import android.graphics.Rect
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.loki.companion.observation.*
import com.loki.companion.ui.Session

class AndroidNode(val info: AccessibilityNodeInfo) : AxNodeSnapshot {
    override val role = info.className.toString()
    override val label = listOfNotNull(info.text, info.contentDescription, info.hintText)
        .distinct().joinToString(" ")
    override val resource = info.viewIdResourceName.orEmpty()
    override val clickable = info.isClickable
    override val password = info.isPassword
    override val enabled = info.isEnabled
    override val focusable = info.isFocusable
    override val editable = info.isEditable
    override val visible = info.isVisibleToUser
    override val scrollable = info.isScrollable
    override val bounds = Rect().also(info::getBoundsInScreen).run { Bounds(left, top, right, bottom) }
    override val childCount = info.childCount
    override fun child(index: Int) = info.getChild(index)?.let(::AndroidNode)
}

class LokiAccessibilityService : AccessibilityService() {
    val gate = ReadGate {
        val root = rootInActiveWindow ?: throw ServiceUnavailable()
        if (root.packageName == packageName) throw ServiceUnavailable()
        AxTreeExtractor().extract(AndroidNode(root), root.packageName.toString())
    }
    override fun onServiceConnected() { Session.bind(this) }
    override fun onAccessibilityEvent(event: AccessibilityEvent) {
        if (event.eventType == AccessibilityEvent.TYPE_TOUCH_INTERACTION_START) Session.touch()
    }
    override fun onInterrupt() { Session.interrupt() }
    override fun onDestroy() { Session.bind(null); super.onDestroy() }
}
