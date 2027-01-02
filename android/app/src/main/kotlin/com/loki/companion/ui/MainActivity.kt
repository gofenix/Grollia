package com.loki.companion.ui

import com.loki.companion.voice.DuplexVoiceSheet
import androidx.compose.foundation.*
import androidx.compose.animation.*
import androidx.compose.animation.core.tween
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.*
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import com.loki.companion.R

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.*
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.*
import androidx.activity.enableEdgeToEdge
import com.loki.companion.protocol.Action

class MainActivity : ComponentActivity() {
    private var overlay by mutableStateOf(false)
    override fun onResume() {
        super.onResume()
        overlay = Settings.canDrawOverlays(this)
        Session.visible = true
        Session.inbox.selected?.let(Session::markRead)
        Session.foreground?.showOverlay()
    }

    override fun onPause() {
        Session.visible = false
        Session.foreground?.showOverlay()
        super.onPause()
    }

    private var destination by mutableStateOf<String?>(null)
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        destination = intent.getStringExtra("openThread")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        Session.restore(this)
        destination = intent.getStringExtra("openThread")
        setContent {
            LokiTheme {
                Column(Modifier.safeDrawingPadding().imePadding()) {
                    when {
                        Session.restoring -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { Fox() }
                        !Session.paired -> Pairing()
                        else -> {
                            val hub = Session.hub
                            var call by remember(hub) { mutableStateOf<String?>(null) }
                            Connected(onOpenVoiceCall = { call = Session.inbox.selected })
                            call?.let { threadId ->
                                if (hub != null) DuplexVoiceSheet(hub, threadId) { call = null }
                            }
                        }
                    }
                }
            }
        }
    }

    @Composable private fun Pairing() {
        var url by rememberSaveable { mutableStateOf("") }
        var code by remember { mutableStateOf("") }
        var scanning by remember { mutableStateOf(false) }
        var unavailable by remember { mutableStateOf(false) }
        val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
            scanning = it
            unavailable = !it
        }
        if (scanning) QrScanner(onClose = { scanning = false }, onFailure = {
            scanning = false
            unavailable = true
        }) { (address, digits) ->
            scanning = false
            url = address
            code = digits
            Session.pair(this@MainActivity, address, digits)
        }
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
            Fox()
            Spacer(Modifier.height(18.dp))
            Text(t("Connect to your Mac", "连接到你的 Mac"), fontSize = 26.sp, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(8.dp))
            Text(t("Find the address and code in Loki → Home Lab.", "在 Mac 的 Loki 设置中打开 Home Lab，获取地址和配对码。"),
                fontSize = 14.sp, color = muted, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
            Spacer(Modifier.height(32.dp))
            Field(url, t("Home Lab URL", "Home Lab 地址"), { url = it }, KeyboardType.Uri)
            Spacer(Modifier.height(12.dp))
            Field(code, t("6-digit pairing code", "六位配对码"), { code = it.filter { c -> c in '0'..'9' }.take(6) }, KeyboardType.Number)
            Spacer(Modifier.height(20.dp))
            ActionButton(if (Session.pairing) t("Connecting…", "连接中…") else t("Connect", "连接"),
                !Session.pairing && url.isNotBlank() && code.length == 6) {
                Session.pair(this@MainActivity, url, code)
            }
            TextButton({ permission.launch(Manifest.permission.CAMERA) }, enabled = !Session.pairing) {
                Symbol(Glyph.Camera, 18)
                Spacer(Modifier.width(8.dp))
                Text(t("Scan QR code", "扫码配对"))
            }
            if (unavailable) Text(t("Camera unavailable. Enter the address and code above.",
                "相机不可用，请手动输入地址和配对码。"), color = muted)
            if (Session.status == "Revoked") Text(t("Access was revoked on your Mac.", "Mac 已撤销访问权限。"), color = muted)
            else if (Session.status.contains("failed")) Text(
                if (Session.status.startsWith("Disconnected")) t("Disconnected locally. Revoke access on your Mac.", "已在本机断开，请在 Mac 上撤销配对。")
                else t("Check the address and pairing code.", "请检查地址和配对码。"), Modifier.padding(top = 16.dp), color = muted)
        }
    }

    @Composable private fun Connected(onOpenVoiceCall: () -> Unit) {
        val haptic = LocalHapticFeedback.current
        val inbox = Session.inbox
        val bot = inbox.bots.firstOrNull { it.id == inbox.selected }
        var page by remember { mutableStateOf("bots") }
        fun open(id: String) {
            inbox.selected = id
            Session.markRead(id)
            page = "chat"
        }
        LaunchedEffect(destination, inbox.synced, bot) {
            if (inbox.synced) {
                destination?.let { id -> if (inbox.bots.any { it.id == id }) open(id) }
                destination = null
            }
            if (page == "chat" && inbox.selected == null) page = "bots"
        }
        var from by rememberSaveable { mutableStateOf("chat") }
        fun control() { from = page; page = "control" }
        fun back() {
            page = if (page == "control" && (from != "chat" || bot != null)) from else "bots"
            if (page == "bots") inbox.selected = null
        }
        BackHandler(page != "bots") { back() }
        val chat = page == "chat"
        val home = page == "bots"
        val settings = t("Settings", "设置")
        val controlTitle = t("Control Mac", "控制 Mac")
        val status = when {
            Session.status == "Reconnecting" -> t("Reconnecting…", "重新连接中…")
            Session.status == "Pairing…" -> t("Connecting…", "连接中…")
            Session.status == "Home Lab request failed" -> t("Request failed", "请求失败")
            Session.status == "Invalid Hub message" -> t("Invalid response", "响应异常")
            !Session.macOnline -> t("Mac offline", "Mac 离线")
            else -> ""
        }
        Row(Modifier.fillMaxWidth().height(56.dp).padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Tool(if (home) settings else t("Back", "返回"), { if (home) page = "settings" else back() }) {
                Symbol(if (home) Glyph.Gear else Glyph.Back, 22)
            }
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(when (page) { "bots" -> "Loki"; "chat" -> bot?.title.orEmpty(); "settings" -> settings; else -> controlTitle },
                    maxLines = 1, overflow = TextOverflow.Ellipsis,
                    fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                if (chat && status.isNotEmpty()) Text(status, fontSize = 12.sp, color = muted)
            }
            when {
                Session.held && page == "control" -> Tool(t("Resume control", "恢复控制"), Session::resume) {
                    Symbol(Glyph.Resume, color = stopRed)
                }
                Session.activeRemoteControl -> Tool(t("Emergency stop", "紧急停止"), {
                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    Session.stop()
                }) { Box(Modifier.size(16.dp).background(stopRed, RoundedCornerShape(4.dp))) }
                chat -> Tool(t("Voice call", "语音通话"), onOpenVoiceCall) { Symbol(Glyph.Waveform, 22) }
                else -> Spacer(Modifier.size(44.dp))
            }
        }
        AnimatedContent(page to bot?.id, transitionSpec = {
            (fadeIn(tween(160)) + slideInHorizontally(tween(180)) { it / 24 }) togetherWith fadeOut(tween(100))
        }, label = "Navigation") { (screen, id) ->
            when (screen) {
                "bots" -> BotList(inbox, status, ::open)
                "chat" -> inbox.bots.firstOrNull { it.id == id }?.let { Chat(it) { control() } }
                "settings" -> Preferences(status) { control() }
                else -> Control()
            }
        }
    }

    @Composable private fun Preferences(status: String, control: () -> Unit) {
        var confirm by remember { mutableStateOf(false) }
        val on = t("On", "已开启")
        val off = t("Off", "未开启")
        Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Group {
                val route = if (Session.transport == "LAN") t("LAN", "局域网") else Session.transport
                Item(Glyph.Desktop, Session.mac, listOfNotNull(status.takeIf { it.isNotBlank() }, route).joinToString(" · "))
                HorizontalDivider(Modifier.padding(start = 49.dp))
                Item(Glyph.Cursor, t("Control Mac", "控制 Mac"), action = control)
            }
            Group {
                PreferenceSwitch(READ_ALOUD, t("Read replies aloud", "语音朗读回复"),
                    t("Tap the mic or send to interrupt", "自动播报并支持打断"))
                HorizontalDivider()
                PreferenceSwitch(PREVIEW, t("Hide notification previews", "通知隐藏正文"), inverted = true)
            }
            Text(t("Phone access", "手机权限"), Modifier.padding(start = 12.dp), fontSize = 14.sp, color = muted)
            Group {
                Item(Glyph.Access, t("Accessibility", "无障碍"), if (Session.accessible) on else off) {
                    startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                }
                HorizontalDivider(Modifier.padding(start = 49.dp))
                Item(Glyph.Layers, t("Display over apps", "悬浮窗"), if (overlay) on else off) {
                    startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
                }
                if (Build.VERSION.SDK_INT >= 33) {
                    HorizontalDivider(Modifier.padding(start = 49.dp))
                    Item(Glyph.Task, t("Notifications", "通知")) {
                        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != android.content.pm.PackageManager.PERMISSION_GRANTED)
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                        else startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
                    }
                }
            }
            Text(t("Accessibility lets your Mac control this phone. Display over apps keeps Stop and approval prompts available.",
                "无障碍允许 Mac 控制手机。悬浮窗用于紧急停止和操作确认。"), Modifier.padding(horizontal = 12.dp), fontSize = 14.sp, color = muted)
            Group { Item(Glyph.Exit, t("Unpair Mac", "取消配对")) { confirm = true } }
        }
        if (confirm) AlertDialog({ confirm = false }, containerColor = paper,
            title = { Text(t("Unpair Mac?", "取消与 Mac 配对？")) },
            text = { Text(t("This ends remote control and clears this phone’s chat.", "这会结束远程控制，并清空手机上的对话。")) },
            confirmButton = { TextButton({ Session.disconnect() }) { Text(t("Unpair", "取消配对")) } },
            dismissButton = { TextButton({ confirm = false }) { Text(t("Cancel", "返回")) } })
    }
}

@Composable private fun Control() {
    if (Session.held) {
        Text(t("Tap ▶ to resume control.", "轻点 ▶ 恢复控制。"),
            Modifier.padding(horizontal = 20.dp, vertical = 12.dp), color = muted)
        return
    }
    val snapshot = Session.remote
    var selected by remember(snapshot) { mutableStateOf<String?>(null) }
    var text by remember(snapshot) { mutableStateOf("") }
    val node = snapshot?.nodes?.find { it.id == selected }
    val state = Session.controlStatus
    val hint = when {
        state == "observing" -> t("Allow access on your Mac.", "请在 Mac 上允许访问。")
        state == "sending" -> t("Sending…", "正在发送…")
        state == "executed" -> t("Action sent. Refresh to continue.", "操作已发送，刷新后继续。")
        state == "lease_expired" -> t("Access expired. Refresh to reconnect.", "访问已过期，请刷新。")
        state == "accessibility_unavailable" -> t("Allow Loki in System Settings → Privacy & Security → Device Control and Data Access (Accessibility on older macOS versions).", "请在 Mac 的系统设置 → 隐私与安全性 → 设备控制和数据访问（旧版为辅助功能）中允许 Loki。")
        state == "permission_denied" -> t("Access declined on your Mac. Refresh to request again.", "Mac 已拒绝访问，刷新后可重新申请。")
        state == "app_closed" -> t("The app closed. Open it on your Mac and refresh.", "应用已关闭，请在 Mac 上重新打开并刷新。")
        state == "stale_observation" || state == "stale_generation" -> t("Window changed. Refresh to continue.", "窗口已变化，请刷新后继续。")
        state == "confirmation_required" -> t("Confirm on your Mac.", "请在 Mac 上确认。")
        state in listOf("explicit_stop", "held", "human_takeover") -> t("Control paused.", "控制已暂停。")
        state == "connection_lost" || state == "offline" -> t("Mac disconnected.", "Mac 已断开。")
        state.isNotEmpty() -> t("Unable to control this window. Refresh and try again.", "无法操作当前窗口，请刷新后重试。")
        snapshot == null -> t("Approve access on your Mac to control one app.", "在 Mac 上批准后，即可控制所选应用。")
        snapshot.nodes.isEmpty() -> t("No accessible controls in this window.", "此窗口没有可用控件。")
        else -> snapshot.app.ifBlank { Session.mac }
    }
    Column(Modifier.fillMaxSize().padding(horizontal = 20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(hint, Modifier.padding(top = 12.dp), color = muted)
        val actionTitle = when {
            snapshot != null || state == "executed" -> t("Refresh", "刷新")
            state.isEmpty() || state == "observing" -> t("Choose an app on Mac", "在 Mac 上选择应用")
            else -> t("Retry", "重试")
        }
        ActionButton(actionTitle, enabled = state != "sending", action = Session::observeMac)
        if (node != null) {
            if (node.editable) Field(text, t("Text to enter", "输入文字"), { text = it })
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                if (node.editable) Button({ Session.send(Action("ax.set_text", selected, text)) }, enabled = state != "sending") {
                    Text(t("Set text", "写入文字"))
                }
                if (node.clickable) Button({ Session.send(Action("ax.click", selected)) }, enabled = state != "sending") {
                    Text(t("Click", "点击"))
                }
            }
        }
        LazyColumn {
            items(snapshot?.nodes.orEmpty(), key = { it.id }) { row ->
                val role = when (row.role.removePrefix("AX")) {
                    "Button" -> t("Button", "按钮")
                    "TextField", "TextArea" -> t("Text field", "文本框")
                    "StaticText" -> t("Text", "文字")
                    else -> row.role.removePrefix("AX")
                }
                Row(Modifier.fillMaxWidth().clickable(enabled = row.enabled && (row.editable || row.clickable)) { selected = row.id }
                    .heightIn(min = 52.dp).padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(row.label.ifBlank { role }, fontSize = 16.sp, maxLines = 3, overflow = TextOverflow.Ellipsis)
                        if (row.label.isNotBlank()) Text(role, fontSize = 13.sp, color = muted)
                    }
                    if (selected == row.id) Symbol(Glyph.Check)
                }
                HorizontalDivider()
            }
        }
    }
}

@Composable private fun BotList(inbox: Inbox, status: String, open: (String) -> Unit) {
    if (inbox.bots.isEmpty()) {
        Column(Modifier.fillMaxSize().padding(horizontal = 32.dp), verticalArrangement = Arrangement.Center,
            horizontalAlignment = Alignment.CenterHorizontally) {
            Fox()
            Spacer(Modifier.height(20.dp))
            Text(when {
                Session.unsupported -> t("Update Loki on your Mac to sync chats.", "请更新 Mac 上的 Loki 以同步对话。")
                !inbox.synced -> if (Session.macOnline) t("Syncing conversations…", "正在同步对话…") else status
                else -> t("Share a conversation in Home Lab on your Mac.", "在 Mac 的 Home Lab 中共享一个对话。")
            }, color = muted, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
            TextButton({ Session.refresh() }) { Text(t("Refresh", "刷新")) }
        }
        return
    }
    LazyColumn(Modifier.fillMaxSize()) {
        if (status.isNotEmpty()) item { Text(status, Modifier.padding(horizontal = 16.dp), color = muted, fontSize = 13.sp) }
        items(inbox.bots, key = { it.id }) { bot ->
            Row(Modifier.fillMaxWidth().heightIn(min = 72.dp).clickable { open(bot.id) }.padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Box(Modifier.size(44.dp).background(fill, CircleShape), contentAlignment = Alignment.Center) {
                    val title = bot.title.trim().ifBlank { "Loki" }
                    Text(title.substring(0, title.offsetByCodePoints(0, 1)).uppercase(),
                        fontSize = 18.sp, fontWeight = FontWeight.Medium)
                }
                Column(Modifier.weight(1f)) {
                    Text(bot.title, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val last = inbox.timelines[bot.id]?.lines?.lastOrNull()
                    val text = remember(bot.preview, last) {
                        singleLinePreview(bot.preview.ifBlank { last?.text.orEmpty().take(120) })
                    }
                    val pending = inbox.pending.lastOrNull { it.thread == bot.id }
                    val subtitle = when (previewState(text, last, pending)) {
                        PreviewState.WAITING -> t("Waiting for Mac…", "等待 Mac…")
                        PreviewState.FAILED -> t("Delivery failed", "发送失败")
                        PreviewState.THINKING -> t("Thinking…", "思考中…")
                        PreviewState.MESSAGE -> text
                        PreviewState.EMPTY -> t("Start a conversation", "开始对话")
                    }
                    Text(subtitle, fontSize = 14.sp, color = muted,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (inbox.watermarks[bot.id]?.unread == true) Box(Modifier.size(8.dp).background(ink, CircleShape))
            }
        }
    }
}

@Composable private fun PreferenceSwitch(key: String, title: String, detail: String? = null, inverted: Boolean = false) {
    val prefs = androidx.compose.ui.platform.LocalContext.current.chatPrefs
    var checked by remember { mutableStateOf(prefs.getBoolean(key, inverted) xor inverted) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, fontSize = 16.sp)
            detail?.let { Text(it, fontSize = 13.sp, color = muted) }
        }
        Switch(checked, {
            checked = it
            prefs.edit().putBoolean(key, it xor inverted).apply()
            if (key == PREVIEW && it) Session.foreground?.clearNotifications()
        }, colors = SwitchDefaults.colors(checkedTrackColor = ink, checkedThumbColor = paper,
            uncheckedTrackColor = fill, uncheckedThumbColor = muted, uncheckedBorderColor = muted))
    }
}
