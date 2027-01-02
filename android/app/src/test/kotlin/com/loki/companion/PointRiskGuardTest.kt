package com.loki.companion

import com.loki.companion.observation.*
import com.loki.companion.safety.*
import org.junit.Assert.*
import org.junit.Test

class PointRiskGuardTest {
    private fun assess(root: Node, id: String = "n1"): Assessment {
        val tree = AxTreeExtractor().extract(root)
        return PointRiskGuard(2f).assess(tree, tree.targets.getValue(id))
    }
    @Test fun bilingualRules() {
        mapOf(Risk.money to listOf("支付", "转账", "Pay now", "Transfer"),
            Risk.delete to listOf("删除", "Delete"), Risk.send to listOf("发送", "Send"),
            Risk.security to listOf("OTP", "密码", "Allow permission", "验证码"),
            Risk.navigation to listOf("Next", "返回")).forEach { (risk, labels) ->
            labels.forEach { assertEquals(it, risk, assess(Node(it,true)).risk) }
        }
    }
    @Test fun clickableAncestorIncludesSiblingLabel() {
        val button = Node(clickable = true, children = listOf(Node("Icon"), Node("Delete")))
        assertEquals(Risk.delete, assess(button, "n2").risk)
    }
    @Test fun iconWithNearbyDraftUsesDensity() {
        fun icon(left: Int) = Node(children = listOf(Node(clickable = true),
            Node("你好", editable = true, bounds = Bounds(left,0,left+10,10))))
        assertEquals(Risk.send, assess(icon(202)).risk)
        assertEquals(Risk.navigation, assess(icon(203)).risk)
    }
    @Test fun confirmationBindsEveryFieldAndLiveContext() {
        fun payment(who: String, amount: String) = assess(Node(children = listOf(
            Node("Pay",true), Node(who), Node(amount))))
        val a = payment("Alice","50")
        val approval = Confirmation("a",3,a,100)
        assertTrue(approval.valid("a",3,a,99))
        assertFalse(approval.valid("b",3,a,99))
        assertFalse(approval.valid("a",4,a,99))
        assertFalse(approval.valid("a",3,a,100))
        assertFalse(approval.valid("a",3,payment("Bob","50"),99))
        assertFalse(approval.valid("a",3,payment("Alice","51"),99))
    }
}
