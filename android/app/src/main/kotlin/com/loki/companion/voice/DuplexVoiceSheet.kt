package com.loki.companion.voice

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.foundation.horizontalScroll
import androidx.compose.ui.unit.dp
import com.loki.companion.transport.HubChannelClient

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DuplexVoiceSheet(hub: HubChannelClient, threadId: String, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val engine = remember(hub, threadId) { FullDuplexVoiceEngine(hub, threadId) }
    val state by engine.state.collectAsState()
    var permission by remember { mutableStateOf<Boolean?>(null) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { permission = it }
    LaunchedEffect(Unit) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
            permission = true
        else request.launch(Manifest.permission.RECORD_AUDIO)
    }
    if (permission == true) {
        LaunchedEffect(engine) { engine.run() }
    }

    val surface = MaterialTheme.colorScheme.surface
    val ink = MaterialTheme.colorScheme.onSurface
    val finished = permission == false || state.phase in listOf("ended", "error")
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = surface, contentColor = ink,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp)
            .padding(bottom = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            val label = when {
                permission == false -> "需要麦克风权限"
                state.phase == "error" -> "语音连接失败"
                state.phase == "ended" -> "通话已结束"
                state.phase == "speaking" -> "回复中"
                state.muted -> "已静音"
                state.phase == "held" -> "已打断"
                state.phase == "listening" -> "聆听中"
                else -> "连接中"
            }
            Text(label, style = MaterialTheme.typography.titleMedium)
            VoiceOrb(if (finished) 0f else state.level, ink, surface)
            Text(state.user, color = ink.copy(alpha = .66f), style = MaterialTheme.typography.bodyMedium,
                maxLines = 1, minLines = 1, softWrap = false, modifier = Modifier.horizontalScroll(rememberScrollState(), reverseScrolling = true))
            Spacer(Modifier.height(6.dp))
            Text(state.agent, style = MaterialTheme.typography.bodyLarge, maxLines = 1, minLines = 1,
                softWrap = false, modifier = Modifier.horizontalScroll(rememberScrollState(), reverseScrolling = true))
            Spacer(Modifier.height(32.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                if (!finished) FilledTonalButton(onClick = engine::toggleMute,
                    colors = ButtonDefaults.filledTonalButtonColors(ink.copy(alpha = .09f), ink),
                    modifier = Modifier.height(52.dp)) { Text(if (state.muted) "取消静音" else "静音") }
                Button(onClick = onDismiss, colors = ButtonDefaults.buttonColors(Color(0xFFCF3038), Color.White),
                    modifier = Modifier.height(52.dp)) { Text(if (finished) "关闭" else "结束通话") }
            }
        }
    }
}

@Composable private fun VoiceOrb(level: Float, ink: Color, surface: Color) {
    val amplitude by animateFloatAsState(level, spring(dampingRatio = .82f, stiffness = 180f), label = "voice")
    Canvas(Modifier.size(256.dp)) {
        val r = size.minDimension * (.31f + .09f * amplitude)
        val highlight = center - Offset(.34f * r, .43f * r)
        drawCircle(Brush.radialGradient(listOf(ink.copy(alpha = .14f), Color.Transparent), center, r * 1.24f), r * 1.24f)
        drawCircle(Brush.radialGradient(listOf(lerp(ink, surface, .45f), ink, lerp(ink, surface, .24f)),
            highlight, r * 1.55f), r)
    }
}
