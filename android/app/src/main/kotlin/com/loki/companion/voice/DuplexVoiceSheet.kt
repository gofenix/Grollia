package com.loki.companion.voice

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.*
import androidx.compose.animation.core.*
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.*
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.*
import androidx.compose.ui.window.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.loki.companion.transport.HubChannelClient
import com.loki.companion.ui.*
import kotlinx.coroutines.delay
import kotlin.math.*

private val night = Color(0xff060609)
private val silver = Color(0xfff4f7ff)
private val frosted = Color(0xffbde5ff)

@Composable
fun DuplexVoiceSheet(hub: HubChannelClient, threadId: String, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val engine = remember(hub, threadId) { FullDuplexVoiceEngine(context, hub, threadId) }
    val state by engine.state.collectAsState()
    val feedback = LocalHapticFeedback.current
    var permission by remember { mutableStateOf<Boolean?>(null) }
    var closing by remember { mutableStateOf(false) }
    val visible = remember { MutableTransitionState(false).apply { targetState = true } }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { permission = it }
    LaunchedEffect(Unit) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
            permission = true
        else request.launch(Manifest.permission.RECORD_AUDIO)
    }
    if (permission == true && !closing) {
        DisposableEffect(owner) {
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) closing = true }
            owner.lifecycle.addObserver(observer)
            onDispose { owner.lifecycle.removeObserver(observer) }
        }
        LaunchedEffect(engine) { engine.run() }
    }
    if (closing) LaunchedEffect(Unit) {
        visible.targetState = false
        delay(190)
        onDismiss()
    }
    var collapsing by remember { mutableStateOf(false) }
    LaunchedEffect(state.interruptions) {
        if (state.interruptions > 0) {
            feedback.performHapticFeedback(HapticFeedbackType.LongPress)
            collapsing = true
            delay(150)
            collapsing = false
        }
    }
    val finished = permission == false || state.phase in listOf("ended", "error")
    val label = when {
        permission == false -> t("Microphone access required", "需要麦克风权限")
        state.phase == "error" -> t("Voice unavailable. Check your Mac.", "语音连接失败，请检查 Mac")
        state.phase == "ended" -> t("Call ended", "通话已结束")
        state.muted -> t("Muted", "已静音")
        state.phase == "speaking" -> t("Speaking", "回复中")
        state.phase == "thinking" -> t("Thinking", "思考中")
        state.phase in listOf("held", "listening") -> t("Listening", "聆听中")
        else -> t("Connecting", "连接中")
    }
    Dialog({ closing = true }, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        FullScreenWindow()
        AnimatedVisibility(visibleState = visible,
            enter = fadeIn(tween(260)) + scaleIn(tween(320), initialScale = .96f),
            exit = fadeOut(tween(180)) + scaleOut(tween(180), targetScale = .96f)) {
            Column(Modifier.fillMaxSize().background(night).safeDrawingPadding().padding(horizontal = 18.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                Spacer(Modifier.height(20.dp))
                Text("Loki", color = silver, fontWeight = FontWeight.SemiBold, fontSize = 19.sp)
                Spacer(Modifier.height(5.dp))
                Crossfade(label, label = "Call state") {
                    Text(it, color = silver.copy(.62f), fontSize = 14.sp, textAlign = TextAlign.Center)
                }
                VoiceOrb(Modifier.fillMaxWidth().weight(1.65f), if (finished) "ended" else if (collapsing) "held" else state.phase, state.level)
                val captions = rememberScrollState()
                LaunchedEffect(captions) {
                    snapshotFlow { captions.maxValue }.collect { height ->
                        if (height != Int.MAX_VALUE) captions.animateScrollTo(height, tween(150))
                    }
                }
                Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = 12.dp)
                    .verticalScroll(captions), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    if (state.user.isNotBlank()) Text(state.user, color = silver.copy(.57f),
                        textAlign = TextAlign.Center, fontSize = 16.sp, lineHeight = 24.sp)
                    Text(state.agent, color = silver, textAlign = TextAlign.Center, fontSize = 21.sp,
                        lineHeight = 32.sp, fontWeight = FontWeight.Medium)
                }
                Row(Modifier.padding(top = 18.dp, bottom = 24.dp), horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                    if (!finished) {
                        val route = state.route
                        VoiceButton(when (route) {
                            Output.Bluetooth -> Glyph.Bluetooth
                            Output.Earpiece -> Glyph.Phone
                            else -> Glyph.Speaker
                        }, when (route) {
                            Output.Bluetooth -> t("Bluetooth", "蓝牙")
                            Output.Wired -> t("Headset", "耳机")
                            Output.Earpiece -> t("Earpiece", "听筒")
                            Output.Speaker -> t("Speaker", "扬声器")
                            null -> t("Audio", "音频")
                        }, enabled = state.routes.size > 1) {
                            val index = state.routes.indexOf(route)
                            engine.select(state.routes[(index + 1) % state.routes.size])
                        }
                        VoiceButton(if (state.muted) Glyph.Mute else Glyph.Mic,
                            if (state.muted) t("Unmute", "取消静音") else t("Mute", "静音"),
                            active = state.muted, action = engine::toggleMute)
                    }
                    VoiceButton(Glyph.Hangup, if (finished) t("Close", "关闭") else t("Hang up", "挂断"),
                        hangup = true) { closing = true }
                }
            }
        }
    }
}

@Composable private fun VoiceButton(icon: Glyph, label: String, active: Boolean = false,
                                    hangup: Boolean = false, enabled: Boolean = true, action: () -> Unit) {
    val feedback = LocalHapticFeedback.current
    Column(Modifier.width(84.dp).clip(androidx.compose.foundation.shape.RoundedCornerShape(22.dp))
        .clickable(role = Role.Button, enabled = enabled) {
            feedback.performHapticFeedback(HapticFeedbackType.LongPress)
            action()
        }, horizontalAlignment = Alignment.CenterHorizontally) {
        val base = when { hangup -> Color(0xffcd3549); active -> silver; else -> Color.White.copy(.095f) }
        Box(Modifier.size(62.dp).background(Brush.verticalGradient(listOf(lerp(base, silver, .06f), base)), CircleShape)
            .border(1.dp, Color.White.copy(.13f), CircleShape), contentAlignment = Alignment.Center) {
            Symbol(icon, if (hangup) 29 else 24, if (active) night else silver)
        }
        Spacer(Modifier.height(9.dp))
        Text(label, color = silver.copy(.85f), fontSize = 12.sp, textAlign = TextAlign.Center)
    }
}

@Composable private fun VoiceOrb(modifier: Modifier, phase: String, level: Float) {
    val clock = rememberInfiniteTransition(label = "Breath").animateFloat(0f, (2 * PI).toFloat(),
        infiniteRepeatable(tween(12000, easing = LinearEasing)), label = "Orbit")
    val amplitude = animateFloatAsState(level, spring(.86f, 380f), label = "RMS")
    val expansion = animateFloatAsState(when (phase) {
        "speaking" -> 1f
        "thinking" -> .89f
        "listening" -> .84f
        "held" -> .54f
        else -> .67f
    }, spring(.76f, 125f), label = "Radius")
    val path = remember { Path() }
    Canvas(modifier) {
        val t = clock.value
        val a = amplitude.value
        val speaking = phase == "speaking"
        val thinking = phase == "thinking"
        val quiet = phase == "connecting" || phase == "ended"
        val r = size.minDimension * .277f * expansion.value *
            (1f + .036f * sin(t * if (thinking) 8 else 3) + a * if (speaking) .22f else .12f)
        if (r < 1f) return@Canvas
        val glow = if (quiet) .12f else .28f + a * .24f
        drawCircle(Brush.radialGradient(listOf(frosted.copy(glow), frosted.copy(glow * .53f),
            Color.Transparent), center, 1.8f * r), r * 1.8f)
        repeat(4) { i ->
            val wave = (t / (2f * PI.toFloat()) * 3f + i * .25f) % 1f
            drawCircle(frosted.copy((1 - wave) * (.12f + a * .2f)), r * (1.06f + wave * .55f),
                style = Stroke(.7.dp.toPx()))
        }
        val highlight = center - Offset(.42f * r, .53f * r)
        val core = Brush.radialGradient(listOf(silver, Color(0xffdce5f4), Color(0xff8293ae),
            Color(0xff38475d), Color(0xffe0efff)), highlight, r * 1.68f)
        val depth = if (speaking) .065f + .12f * a else .025f + .065f * a
        // A shared contour with staggered harmonics gives the membrane depth without bitmap filters.
        repeat(19) { layer ->
            val shift = layer / 18f
            path.rewind()
            for (i in 0..144) {
                val theta = i * (2f * PI.toFloat() / 144)
                val ripples = sin(theta * 3 + 3 * t + shift * 4) * .62f +
                    sin(theta * 5 - t * 4 + shift * 3) * .42f + sin(theta * 8 + t * 5 - shift) * .26f
                val radius = r * (.94f + .14f * shift + depth * ripples)
                val x = center.x + radius * cos(theta)
                val y = center.y + radius * sin(theta)
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            path.close()
            if (layer == 0) drawPath(path, core, alpha = if (quiet) .42f else .97f)
            drawPath(path, silver.copy(.08f + .48f * (1f - shift)), style = Stroke(if (layer == 0) 2.dp.toPx() else .65.dp.toPx()))
        }
        if (thinking) {
            repeat(2) { i ->
                val orbit = r * (1.17f + .08f * i)
                drawArc(if (i == 0) silver else frosted.copy(.58f), t * (720f / PI.toFloat()) + 180f * i,
                    64f + 22f * sin(t * 4), false, center - Offset(orbit, orbit),
                    androidx.compose.ui.geometry.Size(orbit * 2, orbit * 2), style = Stroke(2.dp.toPx(), cap = StrokeCap.Round))
            }
        }
    }
}
