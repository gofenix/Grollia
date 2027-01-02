package com.loki.companion.safety

import com.loki.companion.observation.*

enum class Risk { navigation, send, delete, money, security }
data class Assessment(val risk: Risk, val targetFingerprint: String, val summary: String)
data class Confirmation(val actionId: String, val generation: Long, val assessment: Assessment, val expiresAtMs: Long) {
    fun valid(id: String, epoch: Long, live: Assessment, now: Long) =
        id == actionId && epoch == generation && live == assessment && now < expiresAtMs
}

class PointRiskGuard(private val density: Float) {
    private val rules = listOf(
        Risk.security to "权限|允许|授权|验证码|密码|口令|人脸|指纹|permission|allow|authorize|password|passcode|otp|verification.?code|biometric",
        Risk.money to "支付|付款|转账|汇款|红包|购买|下单|充值|提现|pay|transfer|purchase|checkout|buy|withdraw",
        Risk.delete to "删除|清空|移除|注销|卸载|delete|erase|remove|discard|uninstall",
        Risk.send to "发送|发出|提交|发布|分享|回复|send|submit|post|share|reply"
    ).map { it.first to Regex(it.second, RegexOption.IGNORE_CASE) }

    fun assess(tree: Tree, target: LocalNode): Assessment {
        val button = target.ancestors().firstOrNull { it.source.clickable } ?: target
        val group = tree.raw.filter { node -> node.ancestors().any { it === button } }
        val nearby = tree.raw.filter { it.source.visible && it.source.bounds.distance(button.source.bounds) <= 96 * density }
        val unlabeled = group.none { it.source.label.isNotBlank() }
        val context = (group + if (unlabeled || target.source.editable) nearby else emptyList()).distinctBy { it.source }
        val text = context.joinToString(" ") { it.context }
        val risk = when {
            context.any { it.sensitive } -> Risk.security
            else -> rules.firstOrNull { it.second.containsMatchIn(text) }?.first
                ?: if (unlabeled && nearby.any { it.source.editable && it.source.label.isNotBlank() }) Risk.send
                else Risk.navigation
        }
        // Bind even off-button recipient and amount changes, including locally redacted values.
        val binding = digest(buildString {
            append(tree.snapshot.hash)
            append(target.source.bounds)
            append(target.context)
            tree.raw.forEach { append(it.context.length).append(':').append(it.context).append(it.source.bounds) }
        })
        val summary = if (risk == Risk.security) "Protected field" else
            (group + nearby + tree.raw).filterNot { it.sensitive }.map { it.source.label.trim() }
                .filter { it.isNotEmpty() }.distinct().joinToString(" · ").take(240)
        return Assessment(risk, binding, summary)
    }
}
