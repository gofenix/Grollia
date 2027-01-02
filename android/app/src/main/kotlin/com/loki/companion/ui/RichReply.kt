package com.loki.companion.ui

import androidx.compose.foundation.*
import androidx.compose.animation.core.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.graphics.Color
import kotlinx.coroutines.delay
import java.net.URI
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*

internal sealed interface ReplyBlock {
    data class Heading(val level: Int, val text: String) : ReplyBlock
    data class ListItem(val marker: String, val text: String) : ReplyBlock
    data class Tail(val text: String) : ReplyBlock
    data class Body(val text: String, val quote: Boolean = false) : ReplyBlock
    data class Code(val language: String, val source: String, val open: Boolean = false) : ReplyBlock
    data class Table(val rows: List<List<String>>) : ReplyBlock
}

private val dividerCell = Regex(":?-{3,}:?")
private val inline = Regex("""`[^`\n]+`|\*\*[^*\n]+\*\*|\*[^*\n]+\*|\[([^\]\n]+)]\((https?://[^\s)]+)\)""")
private val heading = Regex("""^(#{1,6})\s+(.+)$""")
private val item = Regex("""^\s*([-*+]|\d+\.)\s+(.+)$""")

internal fun parseReply(raw: String, streaming: Boolean = false): List<ReplyBlock> {
    if (!streaming) return parseBlocks(raw)
    val start = raw.lastIndexOf('\n') + 1
    return appendTail(parseBlocks(raw.substring(0, start), true), raw.substring(start))
}

private fun appendTail(blocks: List<ReplyBlock>, tail: String): List<ReplyBlock> {
    if (tail.isEmpty()) return blocks
    val last = blocks.lastOrNull()
    if (last is ReplyBlock.Code && last.open) {
        val code = if (tail.trimEnd() == "```") last.copy(source = last.source.removeSuffix("\n"), open = false)
            else last.copy(source = last.source + tail)
        return blocks.dropLast(1) + code
    }
    return blocks + ReplyBlock.Tail(tail)
}

private fun parseBlocks(raw: String, streaming: Boolean = false): List<ReplyBlock> {
    val lines = raw.split('\n')
    fun line(i: Int) = lines[i].removeSuffix("\r")
    fun cells(i: Int) = line(i).trim().removeSurrounding("|").split('|').map { it.trim() }
    fun table(i: Int): Boolean {
        if (i + 1 >= lines.size || '|' !in lines[i] || '|' !in lines[i + 1]) return false
        val rule = cells(i + 1)
        return rule.size in 2..32 && rule.all { dividerCell.matches(it) } && cells(i).size == rule.size
    }
    val blocks = mutableListOf<ReplyBlock>()
    var i = 0
    while (i < lines.size) {
        val current = line(i)
        val title = heading.matchEntire(current)
        val entry = item.matchEntire(current)
        when {
            title != null -> {
                blocks += ReplyBlock.Heading(title.groupValues[1].length, title.groupValues[2])
                i++
            }
            entry != null -> {
                val marker = entry.groupValues[1]
                blocks += ReplyBlock.ListItem(if (marker.endsWith(".")) marker else "•", entry.groupValues[2])
                i++
            }
            current.isBlank() -> i++
            current.startsWith("```") -> {
                val start = ++i
                while (i < lines.size && line(i).trimEnd() != "```") i++
                if (i == lines.size) {
                    blocks += if (streaming) ReplyBlock.Code(current.drop(3).trim(),
                        lines.drop(start).joinToString("\n"), open = true)
                    else ReplyBlock.Body(lines.drop(start - 1).joinToString("\n"))
                } else {
                    blocks += ReplyBlock.Code(current.drop(3).trim(), lines.subList(start, i).joinToString("\n"))
                    i++
                }
            }
            current.startsWith(">") -> {
                val quote = mutableListOf<String>()
                while (i < lines.size && line(i).startsWith(">")) quote += line(i++).drop(1).removePrefix(" ")
                blocks += ReplyBlock.Body(quote.joinToString("\n"), true)
            }
            table(i) -> {
                val rows = mutableListOf(cells(i))
                i += 2
                while (i < lines.size && '|' in lines[i] && cells(i).size == rows.first().size) rows += cells(i++)
                blocks += ReplyBlock.Table(rows)
            }
            else -> {
                val start = i++
                while (i < lines.size && lines[i].isNotBlank() && !line(i).startsWith(">") &&
                    !line(i).startsWith("```") && !heading.matches(line(i)) && !item.matches(line(i)) && !table(i)) i++
                blocks += ReplyBlock.Body(lines.subList(start, i).joinToString("\n"))
            }
        }
    }
    return blocks
}

internal fun formatInline(raw: String, background: Color, open: (String) -> Unit): AnnotatedString =
    buildAnnotatedString {
        var offset = 0
        for (match in inline.findAll(raw)) {
            append(raw.substring(offset, match.range.first))
            val value = match.value
            when {
                value.startsWith("`") -> withStyle(SpanStyle(fontFamily = FontFamily.Monospace,
                    background = background, fontSize = 14.sp)) { append(value.drop(1).dropLast(1)) }
                value.startsWith("**") -> withStyle(SpanStyle(fontWeight = FontWeight.Bold)) {
                    append(value.drop(2).dropLast(2))
                }
                value.startsWith("*") -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) {
                    append(value.drop(1).dropLast(1))
                }
                else -> {
                    val url = match.groupValues[2]
                    val uri = runCatching { URI(url) }.getOrNull()
                    if (uri?.host == null || uri.userInfo != null) append(value)
                    else withLink(LinkAnnotation.Url(url, TextLinkStyles(SpanStyle(textDecoration = TextDecoration.Underline))) {
                        open(url)
                    }) { append(match.groupValues[1]) }
                }
            }
            offset = match.range.last + 1
        }
        append(raw.substring(offset))
    }

@Composable private fun styled(raw: String): AnnotatedString {
    val background = ink.copy(.075f)
    val handler = LocalUriHandler.current
    return remember(raw, background, handler) {
        formatInline(raw, background) { runCatching { handler.openUri(it) } }
    }
}

// Draw a rounded background per visual line, preserving text selection
// and link annotations even when a long inline code span wraps.
@Composable private fun Paragraph(raw: String, modifier: Modifier = Modifier) {
    val text = styled(raw)
    val ranges = remember(text) { text.spanStyles.filter { it.item.fontFamily == FontFamily.Monospace } }
    var layout by remember(text) { mutableStateOf<TextLayoutResult?>(null) }
    val color = ink.copy(.065f)
    Text(text, modifier.drawBehind {
        val result = layout ?: return@drawBehind
        for (span in ranges) {
            val first = result.getLineForOffset(span.start)
            val last = result.getLineForOffset(span.end - 1)
            for (i in first..last) {
                val start = maxOf(span.start, result.getLineStart(i))
                val end = minOf(span.end, result.getLineEnd(i, visibleEnd = true))
                if (end <= start) continue
                val bounds = result.getPathForRange(start, end).getBounds()
                drawRoundRect(color, Offset(bounds.left - 2.dp.toPx(), bounds.top + 1.dp.toPx()),
                    androidx.compose.ui.geometry.Size(bounds.width + 4.dp.toPx(), (bounds.height - 2.dp.toPx()).coerceAtLeast(0f)),
                    androidx.compose.ui.geometry.CornerRadius(5.dp.toPx()))
            }
        }
    }, onTextLayout = { if (ranges.isNotEmpty()) layout = it }, fontSize = 16.sp, lineHeight = 24.sp)
}

@Composable internal fun Thinking(label: String = t("Thinking", "思考中")) {
    val progress by rememberInfiniteTransition(label = "Thinking").animateFloat(-1f, 2f,
        infiniteRepeatable(tween(1650, easing = LinearEasing)), label = "Light")
    val center = progress * 110f
    Row(Modifier.height(36.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        LiveDot()
        Text(label, style = TextStyle(fontSize = 15.sp, fontWeight = FontWeight.Medium,
            brush = Brush.horizontalGradient(listOf(muted, ink, muted), center - 80f, center + 80f)))
    }
}

@Suppress("DEPRECATION")
@Composable private fun Copy(label: String, raw: String, tint: Color = muted) {
    val clipboard = LocalClipboardManager.current
    val haptic = LocalHapticFeedback.current
    var copied by remember(raw) { mutableStateOf(false) }
    if (copied) LaunchedEffect(Unit) { delay(1400); copied = false }
    Row(Modifier.height(40.dp).clip(RoundedCornerShape(12.dp)).clickable {
        clipboard.setText(AnnotatedString(raw))
        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
        copied = true
    }.padding(horizontal = 5.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Symbol(if (copied) Glyph.Check else Glyph.Copy, 15, tint)
        Text(if (copied) t("Copied", "已复制") else label, color = tint, fontSize = 12.sp)
    }
}

@Composable private fun CodeCard(block: ReplyBlock.Code) {
    val shape = RoundedCornerShape(17.dp)
    val hint = Color(0xffb8b8c4)
    Column(Modifier.fillMaxWidth().clip(shape).background(Color(0xff101014))
        .border(1.dp, Color.White.copy(.09f), shape)) {
        Row(Modifier.fillMaxWidth().background(Color(0xff1b1b21)).padding(start = 14.dp, end = 9.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(block.language.ifBlank { "code" }, Modifier.weight(1f), color = hint, fontSize = 12.sp,
                fontFamily = FontFamily.Monospace, maxLines = 1)
            Copy(t("Copy code", "复制代码"), block.source, hint)
        }
        SelectionContainer {
            Text(block.source, Modifier.horizontalScroll(rememberScrollState()).padding(14.dp),
                color = Color(0xfff4f4f6), fontSize = 14.sp, lineHeight = 22.sp,
                fontFamily = FontFamily.Monospace, softWrap = false)
        }
    }
}

@Composable internal fun RichReply(raw: String, streaming: Boolean = false, timestamp: Long? = null,
                                   status: String = "completed", retry: (() -> Unit)? = null) {
    val end = if (streaming) raw.lastIndexOf('\n') + 1 else raw.length
    val prefix = raw.substring(0, end)
    val completed = remember(prefix, streaming) { parseBlocks(prefix, streaming) }
    val blocks = appendTail(completed, raw.substring(end))
    val rule = muted
    Column(Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(9.dp)) {
            for (block in blocks) when (block) {
                is ReplyBlock.Tail -> Paragraph(block.text)
                is ReplyBlock.Heading -> SelectionContainer {
                    val size = when (block.level) { 1 -> 24; 2 -> 21; else -> 18 }
                    Text(styled(block.text), Modifier.padding(top = 4.dp), fontSize = size.sp,
                        lineHeight = (size + 7).sp, fontWeight = FontWeight.SemiBold)
                }
                is ReplyBlock.ListItem -> Row {
                    Text(block.marker, Modifier.widthIn(min = 24.dp).padding(end = 6.dp), color = muted, lineHeight = 24.sp)
                    SelectionContainer { Paragraph(block.text) }
                }
                is ReplyBlock.Body -> SelectionContainer {
                    val modifier = if (!block.quote) Modifier else Modifier.drawBehind {
                        drawLine(rule, Offset(1.dp.toPx(), 0f), Offset(1.dp.toPx(), size.height), 2.dp.toPx())
                    }.padding(start = 12.dp)
                    Paragraph(block.text, modifier)
                }
                is ReplyBlock.Code -> CodeCard(block)
                is ReplyBlock.Table -> {
                    val columns = block.rows.first().indices
                    BoxWithConstraints(Modifier.fillMaxWidth()) {
                        val width = (maxWidth / columns.count()).coerceAtLeast(112.dp)
                        Column(Modifier.clip(RoundedCornerShape(14.dp)).border(1.dp, lineColor, RoundedCornerShape(14.dp))
                            .horizontalScroll(rememberScrollState())) {
                            block.rows.forEachIndexed { index, row ->
                                Row(Modifier.background(if (index == 0) ink.copy(.06f) else Color.Transparent)) {
                                    row.forEach { cell ->
                                        Text(styled(cell), Modifier.width(width).padding(12.dp), fontSize = 14.sp,
                                            lineHeight = 20.sp, fontWeight = if (index == 0) FontWeight.SemiBold else FontWeight.Normal)
                                    }
                                }
                                HorizontalDivider(Modifier.width(width * columns.count()), thickness = Dp.Hairline)
                            }
                        }
                    }
                }
            }
        }
        if (!streaming) {
            if (raw.isBlank()) Text(t("No reply", "暂无回复"), color = muted)
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(9.dp)) {
                if (raw.isNotBlank()) Copy(t("Copy", "复制"), raw)
                if (retry != null) Row(Modifier.height(40.dp).clip(RoundedCornerShape(12.dp)).clickable(onClick = retry)
                    .padding(horizontal = 5.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Symbol(Glyph.Retry, 15, muted)
                    Text(t("Retry", "重试"), color = muted, fontSize = 12.sp)
                }
                Spacer(Modifier.weight(1f))
                Text(when {
                    status == "failed" -> t("Failed", "失败")
                    status in listOf("canceled", "cancelled") -> t("Cancelled", "已取消")
                    timestamp != null -> remember(timestamp) {
                        java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(timestamp))
                    }
                    status in listOf("completed", "succeeded") -> t("Completed", "已完成")
                    else -> ""
                }, fontSize = 11.sp, color = muted)
            }
        }
    }
}
