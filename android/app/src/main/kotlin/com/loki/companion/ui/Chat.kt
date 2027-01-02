package com.loki.companion.ui

import android.graphics.ImageDecoder
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.*
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import kotlin.math.sin
import kotlin.math.abs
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
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun Chat(bot: Bot, inCall: Boolean, voiceCall: () -> Unit, control: () -> Unit) {
    val haptic = LocalHapticFeedback.current
    val inbox = Session.inbox
    val draft = inbox.drafts[bot.id].orEmpty()
    fun draft(value: String) { inbox.drafts[bot.id] = value }
    var sheet by remember { mutableStateOf<String?>(null) }
    var failed by remember { mutableStateOf(false) }
    val voice = rememberVoice(bot.id, inCall, ::draft)
    val images = inbox.photos[bot.id].orEmpty()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var preparing by remember { mutableStateOf(false) }
    val imageError = t("Couldn’t add photo.", "无法添加图片。")
    fun add(source: ImageDecoder.Source, temporary: java.io.File? = null) {
        if (preparing || images.size >= 4) {
            temporary?.delete()
            return
        }
        preparing = true
        scope.launch {
            try {
                val image = withContext(Dispatchers.IO) { runCatching { prepareImage(source) }.getOrNull() }
                if (image == null) voice.hint = imageError
                else inbox.photos[bot.id] = inbox.photos[bot.id].orEmpty() + image
            } finally {
                temporary?.delete()
                preparing = false
            }
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) {
        if (it != null) add(ImageDecoder.createSource(context.contentResolver, it))
    }
    var captureName by rememberSaveable { mutableStateOf<String?>(null) }
    val cameraDir = remember(context) { java.io.File(context.cacheDir, "camera") }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { success ->
        captureName?.let { name ->
            val file = java.io.File(cameraDir, name)
            if (success) add(ImageDecoder.createSource(file), file) else file.delete()
        }
        captureName = null
    }
    val cameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) runCatching {
            cameraDir.mkdirs()
            val file = java.io.File.createTempFile("capture", ".jpg", cameraDir)
            captureName = file.name
            camera.launch(androidx.core.content.FileProvider.getUriForFile(context, "${context.packageName}.camera", file))
        }.onFailure {
            captureName?.let { java.io.File(cameraDir, it).delete() }
            captureName = null
            voice.hint = imageError
        } else voice.hint = imageError
    }
    val timeline = inbox.timelines[bot.id]
    val lines = timeline?.lines.orEmpty()
    val jobs = timeline?.jobs.orEmpty()
    val pending = inbox.pending.filter { it.thread == bot.id }
    val count = lines.size + pending.size
    val active = remember(jobs) { activeTasks(jobs) }
    val list = rememberLazyListState(initialFirstVisibleItemIndex = count)
    var follow by remember(bot.id) { mutableStateOf(true) }
    val dragging by list.interactionSource.collectIsDraggedAsState()
    LaunchedEffect(list) {
        snapshotFlow { dragging to list.canScrollForward }.collect { (manual, ahead) ->
            if (manual || !ahead) follow = !ahead
        }
    }
    val sendLabel = t("Send", "发送")
    fun submit(sent: Boolean, clear: Boolean = false) {
        failed = !sent
        if (sent) follow = true
        if (sent && clear) {
            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
            draft("")
        }
        sheet = null
    }
    fun resend(original: ChatLine) {
        voice.interrupt()
        scope.launch {
            val photos = inbox.images(bot.id, original.id)
            val attachments = photos.ifEmpty {
                val files = Session.thumbnails?.find(bot.id, original.id).orEmpty()
                withContext(Dispatchers.IO) {
                    runCatching {
                        files.map { ChatImage("photo.jpg", java.util.Base64.getEncoder().encodeToString(it.readBytes())) }
                    }.getOrNull()
                }
            }
            submit(attachments != null && Session.homeChat(bot, original.text, attachments))
        }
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
            Box(Modifier.fillMaxWidth().weight(1f)) {
                LazyColumn(Modifier.fillMaxSize(), state = list,
                    contentPadding = PaddingValues(horizontal = 19.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
                    itemsIndexed(lines, key = { _, line -> line.id }) { index, line ->
                        if (line.user) {
                            val images = inbox.images(bot.id, line.id)
                            val files = if (images.isEmpty()) Session.thumbnails?.find(bot.id, line.id).orEmpty() else emptyList()
                            UserBubble(line.text, images, files)
                        }
                        else if (line.text.isBlank() && line.status == "running") Thinking()
                        else {
                            val prompt = previousPrompt(lines, index)
                            RichReply(line.text, line.status == "running", line.timestamp, line.status,
                                retry = prompt?.let { { resend(it) } })
                        }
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
                val latest by rememberUpdatedState(count to lines.lastOrNull())
                LaunchedEffect(list) {
                    snapshotFlow { Triple(latest, list.layoutInfo.viewportEndOffset, follow) }.conflate().collect {
                        if (follow && !dragging) list.scrollToItem(latest.first)
                        delay(60)
                    }
                }
                androidx.compose.animation.AnimatedVisibility(!follow && list.canScrollForward,
                    Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp),
                    enter = fadeIn() + scaleIn(), exit = fadeOut() + scaleOut()) {
                    Surface(shape = CircleShape, color = elevated, shadowElevation = 5.dp,
                        border = BorderStroke(1.dp, lineColor)) {
                        Tool(t("Back to bottom", "回到底部"), {
                            scope.launch { list.animateScrollToItem(count); follow = true }
                        }) { Symbol(Glyph.Down, 19) }
                    }
                }
            }
        }
        if (active.isNotEmpty()) {
            var expanded by rememberSaveable(bot.id) { mutableStateOf(false) }
            Column(Modifier.padding(horizontal = 14.dp).clip(RoundedCornerShape(20.dp))
                .background(elevated).border(1.dp, lineColor, RoundedCornerShape(20.dp))) {
                Row(Modifier.fillMaxWidth().clickable { expanded = !expanded }.padding(horizontal = 14.dp, vertical = 11.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    LiveDot(active.any { it.status == "running" })
                    Text(active.singleOrNull()?.title ?: t("${active.size} live tasks", "${active.size} 项后台任务"),
                        Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 14.sp)
                    active.singleOrNull()?.let { Text(jobStatus(it.status), color = muted, fontSize = 12.sp) }
                    Symbol(if (expanded) Glyph.Close else Glyph.Next, 15, muted)
                }
                AnimatedVisibility(expanded) {
                    Column(Modifier.heightIn(max = 170.dp).verticalScroll(rememberScrollState()).padding(horizontal = 12.dp)) {
                        active.forEach { job -> key(job.id) { JobControls(bot, job, single = active.size == 1) { sheet = job.id } } }
                    }
                }
            }
        }
        if (failed) Text(t("Couldn’t send. Check your connection.", "发送失败，请检查连接。"), Modifier.padding(horizontal = 20.dp), color = muted)
        if (voice.hint.isNotEmpty() || preparing) Text(if (preparing) t("Preparing photo…", "正在处理图片…") else voice.hint,
            Modifier.padding(horizontal = 20.dp), color = muted, fontSize = 13.sp)
        if (images.isNotEmpty()) Box(Modifier.padding(horizontal = 16.dp, vertical = 6.dp)) {
            Thumbnails(images) { index -> inbox.photos[bot.id] = images.filterIndexed { i, _ -> i != index } }
        }
        val shape = RoundedCornerShape(30.dp)
        Row(Modifier.navigationBarsPadding().imePadding().padding(horizontal = 12.dp, vertical = 10.dp)
            .fillMaxWidth().shadow(10.dp, shape, ambientColor = Color.Black.copy(.26f), spotColor = Color.Black.copy(.22f))
            .background(Brush.verticalGradient(listOf(lerp(fill, ink, .022f), fill)), shape)
            .border(1.dp, lineColor, shape).padding(6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            if (voice.listening) {
                TextButton(voice::cancel) { Text(t("Cancel", "取消")) }
                if (voice.recognizing) {
                    Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
                        Thinking(t("Transcribing", "识别中"))
                    }
                } else {
                    RecordingWave(Modifier.weight(1f), voice.level)
                    Text("%02d:%02d".format(voice.seconds / 60, voice.seconds % 60), Modifier.padding(horizontal = 8.dp),
                        color = muted, fontSize = 13.sp)
                    Button({ voice.commit() }, contentPadding = PaddingValues(horizontal = 15.dp)) {
                        Text(t("Done", "识别"))
                    }
                }
            } else {
                Tool(t("More options", "更多操作"), { sheet = "menu" }) { Symbol(Glyph.Plus, 23) }
                Field(draft, t("Message ${bot.title}", "给 ${bot.title} 发消息"), {
                    draft(it)
                    failed = false
                    voice.hint = ""
                }, lines = 5, modifier = Modifier.weight(1f).heightIn(min = 44.dp).padding(horizontal = 4.dp, vertical = 6.dp))
                if (showSend(draft, images.size)) {
                    Box(Modifier.size(44.dp).clip(CircleShape).background(ink.copy(alpha = if (preparing) .32f else 1f))
                        .clickable(enabled = !preparing, role = Role.Button) {
                            voice.interrupt()
                            voice.hint = ""
                            val sent = Session.homeChat(bot, draft, images)
                            if (sent) inbox.photos.remove(bot.id)
                            submit(sent, true)
                        }.semantics { contentDescription = sendLabel }, contentAlignment = Alignment.Center) {
                        Symbol(Glyph.Send, 22, paper)
                    }
                } else {
                    Tool(t("Dictate", "听写"), {
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                        voice.mic()
                    }) { Symbol(Glyph.Mic, 21) }
                    Row(Modifier.height(42.dp).clip(CircleShape).background(ink).clickable(role = Role.Button) {
                        voice.interrupt()
                        voiceCall()
                    }.padding(horizontal = 13.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Symbol(Glyph.Waveform, 18, paper)
                        Text(t("Voice", "语音"), color = paper, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                    }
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
                        Item(Glyph.Photo, t("Photos", "相册图片")) {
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
                    job.message?.takeIf { it.isNotBlank() }?.let { RichReply(it, status = job.status) }
                    if (job in active) {
                        val resume = job.status in listOf("waiting", "paused")
                        var steer by remember(job.id) { mutableStateOf("") }
                        Field(steer, t("Additional instructions", "补充要求"), { steer = it }, lines = 4)
                        ActionButton(t("Send instructions", "发送补充要求"), steer.isNotBlank()) {
                            submit(Session.homeJob(bot, "steer", job.id, steer))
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
                    val bubble = RoundedCornerShape(23.dp, 23.dp, 7.dp, 23.dp)
                    Text(text, Modifier.background(fill, bubble).border(1.dp, lineColor, bubble)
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

internal fun showSend(draft: String, attachments: Int) = draft.isNotBlank() || attachments > 0

internal fun previousPrompt(lines: List<ChatLine>, index: Int): ChatLine? {
    for (i in index - 1 downTo 0) if (lines[i].user) return lines[i]
    return null
}

@Composable internal fun JobControls(bot: Bot, job: Session.HomeJob, single: Boolean = false, steer: (() -> Unit)? = null) {
    var failed by remember { mutableStateOf(false) }
    val resume = job.status == "waiting" || job.status == "paused"
    fun send(action: String) { failed = !Session.homeJob(bot, action, job.id) }
    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        if (!single) Text(if (steer == null) "${bot.title} · ${job.title}" else job.title,
            fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (single) Spacer(Modifier.weight(1f))
            else Text(jobStatus(job.status), color = muted, fontSize = 12.sp, modifier = Modifier.weight(1f))
            TextButton({ send(if (resume) "resume" else "pause") }) {
                Text(if (resume) t("Resume", "继续") else t("Pause", "暂停"), fontSize = 13.sp)
            }
            if (steer != null) TextButton(steer) { Text(t("Steer", "补充"), fontSize = 13.sp) }
            TextButton({ send("cancel") }) { Text(t("Cancel", "取消"), color = muted, fontSize = 13.sp) }
        }
        if (failed) Text(t("Check your connection.", "请检查连接。"), fontSize = 12.sp, color = muted)
    }
}

@Composable private fun RecordingWave(modifier: Modifier, amplitude: Float) {
    val time = rememberInfiniteTransition(label = "Recording").animateFloat(0f, 6.283185f,
        infiniteRepeatable(tween(1150, easing = LinearEasing)), label = "Wave")
    val color = ice
    Canvas(modifier.height(38.dp)) {
        val gap = 5.dp.toPx()
        repeat((size.width / gap).toInt()) { i ->
            val x = (i + .5f) * gap
            val height = (2f + (3f + 13f * amplitude) * abs(sin(i * .65f + time.value))).dp.toPx()
            drawLine(color, Offset(x, center.y - height), Offset(x, center.y + height), 2.5.dp.toPx(), StrokeCap.Round)
        }
    }
}
