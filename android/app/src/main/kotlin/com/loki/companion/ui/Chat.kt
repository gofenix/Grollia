package com.loki.companion.ui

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
@Composable internal fun Chat(control: () -> Unit) {
    var draft by rememberSaveable { mutableStateOf("") }
    var sheet by remember { mutableStateOf<String?>(null) }
    var failed by remember { mutableStateOf(false) }
    val turns = Session.conversation.turns
    val jobs = Session.jobs
    val list = rememberLazyListState()
    fun submit(sent: Boolean, clear: Boolean = false) {
        failed = !sent
        if (sent && clear) draft = ""
        sheet = null
    }
    Column(Modifier.fillMaxSize()) {
        if (turns.isEmpty() && jobs.isEmpty()) {
            Column(Modifier.weight(1f).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center) {
                Fox()
                Spacer(Modifier.height(16.dp))
                Text(t("How can I help?", "有什么可以帮你？"), fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            }
        } else {
            LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = list,
                contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                items(turns, key = { it.id }) { turn ->
                    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                        Box(Modifier.fillMaxWidth(.82f).align(Alignment.End), contentAlignment = Alignment.CenterEnd) {
                            SelectionContainer {
                                Text(turn.prompt, Modifier.background(fill, RoundedCornerShape(20.dp))
                                    .padding(horizontal = 16.dp, vertical = 10.dp), fontSize = 16.sp, lineHeight = 24.sp)
                            }
                        }
                        if (turn.reply.isNotEmpty()) SelectionContainer {
                            Text(turn.reply, fontSize = 16.sp, lineHeight = 24.sp)
                        }
                        if (turn.interrupted || turn.reply.isEmpty()) Text(when {
                            turn.interrupted -> t("Reply interrupted", "回复已中断")
                            turn.delayed -> t("Still waiting for your Mac…", "仍在等待 Mac 回复…")
                            turn.pending -> t("Thinking…", "思考中…")
                            else -> t("No reply", "暂无回复")
                        }, color = muted, fontSize = 14.sp)
                    }
                }
                items(jobs, key = { "job-" + it.id }) { job ->
                    Group { Item(Glyph.Task, job.title, jobStatus(job.status)) { sheet = job.id } }
                }
                item { Spacer(Modifier.height(1.dp)) }
            }
            LaunchedEffect(turns.size, jobs.size) { list.scrollToItem(turns.size + jobs.size) }
            LaunchedEffect(turns.lastOrNull()?.reply) {
                if (!list.isScrollInProgress && list.layoutInfo.visibleItemsInfo.lastOrNull()?.index == turns.size + jobs.size)
                    list.scrollToItem(turns.size + jobs.size)
            }
        }
        if (failed) Text(t("Couldn’t send. Check your connection.", "发送失败，请检查连接。"), Modifier.padding(horizontal = 20.dp), color = muted)
        Row(Modifier.padding(12.dp).fillMaxWidth().heightIn(min = 54.dp).background(fill, RoundedCornerShape(27.dp))
            .padding(5.dp), verticalAlignment = Alignment.CenterVertically) {
            Tool(t("More options", "更多操作"), { sheet = "menu" }) { Symbol(Glyph.Plus, 22) }
            Field(draft, t("Message Loki", "给 Loki 发消息"), { draft = it; failed = false }, lines = 5,
                modifier = Modifier.weight(1f).heightIn(min = 44.dp).padding(horizontal = 4.dp, vertical = 6.dp))
            val send = t("Send", "发送")
            Box(Modifier.size(44.dp).clip(CircleShape).clickable(enabled = draft.isNotBlank(), role = Role.Button) {
                submit(Session.homeChat(draft), true)
            }.semantics { contentDescription = send }, contentAlignment = Alignment.Center) {
                Box(Modifier.size(36.dp).background(ink.copy(alpha = if (draft.isBlank()) .32f else 1f), CircleShape),
                    contentAlignment = Alignment.Center) { Symbol(Glyph.Send, 21, paper) }
            }
        }
    }
    val id = sheet ?: return
    val job = jobs.firstOrNull { it.id == id }
    ModalBottomSheet(onDismissRequest = { sheet = null }, containerColor = paper,
        shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start = 16.dp, end = 16.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            when {
                id == "menu" -> {
                    Item(Glyph.Task, t("Start a background task", "新建后台任务")) { sheet = "new" }
                    Item(Glyph.Cursor, t("Control Mac", "控制 Mac")) { sheet = null; control() }
                }
                id == "new" -> {
                    Field(draft, t("Describe the task", "描述任务"), { draft = it }, lines = 5)
                    ActionButton(t("Start task", "开始任务"), draft.isNotBlank()) { submit(Session.homeJob("start", text = draft), true) }
                }
                job != null -> {
                    Text(job.title, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                    Text(jobStatus(job.status), color = muted)
                    job.message?.takeIf { it.isNotBlank() }?.let { SelectionContainer { Text(it, fontSize = 16.sp, lineHeight = 24.sp) } }
                    if (job.status in listOf("queued", "running", "waiting", "paused")) {
                        val resume = job.status in listOf("waiting", "paused")
                        Field(draft, t("Additional instructions", "补充要求"), { draft = it }, lines = 4)
                        ActionButton(t("Send instructions", "发送补充要求"), draft.isNotBlank()) {
                            submit(Session.homeJob("steer", job.id, draft), true)
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            TextButton({ submit(Session.homeJob(if (resume) "resume" else "pause", job.id)) }) {
                                Text(if (resume) t("Resume", "继续") else t("Pause", "暂停"))
                            }
                            TextButton({ submit(Session.homeJob("cancel", job.id)) }) { Text(t("Cancel task", "取消任务")) }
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
