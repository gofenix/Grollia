package com.loki.companion.ui

import android.graphics.ImageDecoder
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.Crossfade
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import kotlinx.coroutines.flow.conflate
import androidx.compose.animation.core.*
import androidx.compose.ui.platform.LocalContext
import com.loki.companion.transport.ChatImage
import kotlinx.coroutines.*
import androidx.compose.foundation.*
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun Chat(bot: Bot, control: () -> Unit) {
    val haptic = LocalHapticFeedback.current
    val inbox = Session.inbox
    val draft = inbox.drafts[bot.id].orEmpty()
    fun draft(value: String) { inbox.drafts[bot.id] = value }
    var sheet by remember { mutableStateOf<String?>(null) }
    var failed by remember { mutableStateOf(false) }
    val voice = rememberVoice(bot.id, ::draft)
    val images = inbox.photos[bot.id].orEmpty()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var preparing by remember { mutableStateOf(false) }
    val imageError = t("Couldn’t add photo.", "无法添加图片。")
    fun add(source: ImageDecoder.Source?, bitmap: android.graphics.Bitmap?) {
        if (preparing || images.size >= 4) return
        preparing = true
        scope.launch {
            val image = withContext(Dispatchers.IO) { runCatching { prepareImage(source, bitmap) }.getOrNull() }
            if (image == null) voice.hint = imageError
            else inbox.photos[bot.id] = inbox.photos[bot.id].orEmpty() + image
            preparing = false
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) {
        if (it != null) add(ImageDecoder.createSource(context.contentResolver, it), null)
    }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicturePreview()) {
        if (it != null) add(null, it)
    }
    val cameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) runCatching { camera.launch(null) }.onFailure { voice.hint = imageError }
        else voice.hint = imageError
    }
    val timeline = inbox.timelines[bot.id]
    val lines = timeline?.lines.orEmpty()
    val jobs = timeline?.jobs.orEmpty()
    val pending = inbox.pending.filter { it.thread == bot.id }
    val count = lines.size + pending.size
    val active = remember(jobs) { activeTasks(jobs) }
    val list = rememberLazyListState(initialFirstVisibleItemIndex = count)
    var follow by remember(bot.id) { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress to list.canScrollForward }.collect { (scrolling, ahead) ->
            if (scrolling || !ahead) follow = !ahead
        }
    }
    fun submit(sent: Boolean, clear: Boolean = false) {
        failed = !sent
        if (sent && clear) {
            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
            draft("")
            follow = true
        }
        sheet = null
    }
    Column(Modifier.fillMaxSize()) {
        if (count == 0) {
            Column(Modifier.weight(1f).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center) {
                Fox()
                Spacer(Modifier.height(16.dp))
                Text(if (timeline == null) t("Syncing…", "正在同步…") else t("How can I help?", "有什么可以帮你？"), fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            }
        } else {
            LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = list,
                contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                items(lines, key = { it.id }) { line ->
                    if (line.user) {
                        val images = inbox.images(bot.id, line.id)
                        val files = if (images.isEmpty()) Session.thumbnails?.find(bot.id, line.id).orEmpty() else emptyList()
                        UserBubble(line.text, images, files)
                    }
                    else if (line.text.isNotEmpty()) RichReply(line.text, line.status == "running")
                    else Text(if (line.status == "running") t("Thinking…", "思考中…") else t("No reply", "暂无回复"),
                        color = muted, fontSize = 14.sp)
                }
                items(pending, key = { "pending-" + it.id }) { item ->
                    UserBubble(item.text, item.attachments)
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text(when {
                            Session.storageError -> t("Couldn’t save", "保存失败")
                            item.error != null -> item.error.ifBlank { t("Not sent", "未发送") }
                            !Session.macOnline -> t("Waiting for Mac", "等待 Mac 上线")
                            else -> t("Sending…", "发送中…")
                        }, Modifier.weight(1f), color = muted, fontSize = 13.sp)
                        if (item.error != null || Session.storageError) {
                            TextButton({ Session.retry(item.id) }) { Text(t("Retry", "重试")) }
                            TextButton({ Session.discard(item.id) }) { Text(t("Discard", "删除")) }
                        }
                    }
                }
                item(key = "tail") { Spacer(Modifier.height(1.dp)) }
            }
            val latest by rememberUpdatedState(Triple(count, lines.lastOrNull(), active.isEmpty()))
            LaunchedEffect(list) {
                snapshotFlow { latest }.conflate().collect {
                    if (follow && !list.isScrollInProgress) list.scrollToItem(latest.first)
                    delay(80)
                }
            }
        }
        if (active.isNotEmpty()) {
            val single = active.singleOrNull()
            val title = single?.title ?: t("${active.size} tasks in progress", "${active.size} 项任务进行中")
            Box(Modifier.padding(horizontal = 12.dp)) {
                Group { TaskRow(title, single?.let { jobStatus(it.status) }.orEmpty()) { sheet = single?.id ?: "tasks" } }
            }
        }
        if (failed) Text(t("Couldn’t send. Check your connection.", "发送失败，请检查连接。"), Modifier.padding(horizontal = 20.dp), color = muted)
        if (voice.hint.isNotEmpty() || preparing) Text(if (preparing) t("Preparing photo…", "正在处理图片…") else voice.hint,
            Modifier.padding(horizontal = 20.dp), color = muted, fontSize = 13.sp)
        if (images.isNotEmpty()) Box(Modifier.padding(horizontal = 16.dp)) {
            Thumbnails(images) { index -> inbox.photos[bot.id] = images.filterIndexed { i, _ -> i != index } }
        }
        Row(Modifier.padding(12.dp).fillMaxWidth().heightIn(min = 54.dp).background(fill, RoundedCornerShape(27.dp))
            .padding(5.dp), verticalAlignment = Alignment.CenterVertically) {
            val listening = voice.listening
            val message = if (listening) voice.transcript else draft
            val canSend = message.isNotBlank() || images.isNotEmpty()
            if (listening) {
                Tool(t("Cancel", "取消"), voice::cancel) { Symbol(Glyph.Close) }
                val pulse by rememberInfiniteTransition(label = "Listening").animateFloat(.4f, 1f,
                    infiniteRepeatable(tween(600), RepeatMode.Reverse), label = "Pulse")
                Box(Modifier.size((6 + 8 * voice.level).dp).background(ink.copy(alpha = pulse), CircleShape))
                Text(message.ifBlank { t("Listening…", "正在聆听…") }, Modifier.weight(1f).padding(horizontal = 8.dp),
                    maxLines = 3, overflow = TextOverflow.Ellipsis)
            } else {
                Tool(t("More options", "更多操作"), { sheet = "menu" }) { Symbol(Glyph.Plus, 22) }
                Field(draft, t("Message ${bot.title}", "给 ${bot.title} 发消息"), { draft(it); failed = false; voice.hint = "" }, lines = 5,
                    modifier = Modifier.weight(1f).heightIn(min = 44.dp).padding(horizontal = 4.dp, vertical = 6.dp))
            }
            val mic = !listening && !canSend
            val label = if (mic) t("Voice input", "语音输入") else t("Send", "发送")
            val enabled = !preparing && (mic || canSend)
            Box(Modifier.size(44.dp).clip(CircleShape).clickable(enabled = enabled, role = Role.Button) {
                if (mic) voice.mic() else {
                    voice.interrupt()
                    voice.hint = ""
                    val sent = Session.homeChat(bot, message, images)
                    if (sent) inbox.photos.remove(bot.id) else draft(message)
                    submit(sent, true)
                }
            }.semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
                Crossfade(mic, label = "Composer action") { showMic ->
                    Box(Modifier.size(36.dp).background(ink.copy(alpha = if (enabled) 1f else .32f), CircleShape),
                        contentAlignment = Alignment.Center) { Symbol(if (showMic) Glyph.Mic else Glyph.Send, 21, paper) }
                }
            }
        }
    }
    val id = sheet ?: return
    val job = jobs.firstOrNull { it.id == id }
    ModalBottomSheet(onDismissRequest = { sheet = null }, containerColor = paper,
        shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)) {
        if (id == "tasks") {
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
                Text(t("Tasks", "任务"), Modifier.padding(start = 16.dp, bottom = 8.dp),
                    fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), contentPadding = PaddingValues(bottom = 24.dp)) {
                    items(jobs, key = { it.id }) { item ->
                        TaskRow(item.title, jobStatus(item.status)) { sheet = item.id }
                    }
                }
            }
        } else Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start = 16.dp, end = 16.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            when {
                id == "menu" -> {
                    if (images.size < 4 && !preparing) {
                        Item(Glyph.Photo, t("Photos / screenshots", "图片 / 截图")) {
                            sheet = null
                            runCatching { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }
                                .onFailure { voice.hint = imageError }
                        }
                        Item(Glyph.Camera, t("Take photo", "拍照")) {
                            sheet = null
                            cameraPermission.launch(android.Manifest.permission.CAMERA)
                        }
                    }
                    if (jobs.isNotEmpty()) TaskRow(t("Tasks", "任务"), "") { sheet = "tasks" }
                    Item(Glyph.Cursor, t("Control Mac", "控制 Mac")) { sheet = null; control() }
                }
                job != null -> {
                    Row(Modifier.height(52.dp).fillMaxWidth().clickable { sheet = "tasks" },
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        Symbol(Glyph.Back)
                        Text(t("Tasks", "任务"), fontSize = 16.sp)
                    }
                    Text(job.title, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                    Text(jobStatus(job.status), color = muted)
                    job.message?.takeIf { it.isNotBlank() }?.let { RichReply(it) }
                    if (job in active) {
                        val resume = job.status in listOf("waiting", "paused")
                        Field(draft, t("Additional instructions", "补充要求"), { draft(it) }, lines = 4)
                        ActionButton(t("Send instructions", "发送补充要求"), draft.isNotBlank()) {
                            voice.interrupt()
                            submit(Session.homeJob(bot, "steer", job.id, draft), true)
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            TextButton({ submit(Session.homeJob(bot, if (resume) "resume" else "pause", job.id)) }) {
                                Text(if (resume) t("Resume", "继续") else t("Pause", "暂停"))
                            }
                            TextButton({ submit(Session.homeJob(bot, "cancel", job.id)) }) { Text(t("Cancel task", "取消任务")) }
                        }
                    }
                }
                else -> Text(t("Task unavailable", "任务已不可用"))
            }
        }
    }
}

@Composable private fun jobStatus(value: String) = when (value) {
    "running" -> t("Running", "进行中")
    "waiting" -> t("Waiting", "等待中")
    "paused" -> t("Paused", "已暂停")
    "queued" -> t("Queued", "排队中")
    "completed", "succeeded" -> t("Completed", "已完成")
    "failed" -> t("Failed", "失败")
    "cancelled", "canceled" -> t("Cancelled", "已取消")
    else -> value
}

@Composable private fun UserBubble(text: String, images: List<ChatImage>, files: List<java.io.File> = emptyList()) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
        Box(Modifier.fillMaxWidth(.82f), contentAlignment = Alignment.CenterEnd) {
            Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Thumbnails(images, files)
                if (text.isNotBlank()) SelectionContainer {
                    Text(text, Modifier.background(fill, RoundedCornerShape(20.dp))
                        .padding(horizontal = 16.dp, vertical = 10.dp), fontSize = 16.sp, lineHeight = 24.sp)
                }
            }
        }
    }
}


internal fun activeTasks(jobs: List<Session.HomeJob>) =
    jobs.filter { it.status in setOf("queued", "running", "waiting", "paused") }

@Composable private fun TaskRow(title: String, status: String, open: () -> Unit) {
    Row(Modifier.fillMaxWidth().height(52.dp).clickable(onClick = open).padding(horizontal = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Symbol(Glyph.Task)
        Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 16.sp)
        if (status.isNotEmpty()) Text(status, maxLines = 1, color = muted, fontSize = 12.sp)
        Symbol(Glyph.Next, 16, muted)
    }
}
