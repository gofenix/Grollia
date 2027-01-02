package com.loki.companion.ui

import androidx.compose.foundation.*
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
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*

internal sealed interface ReplyBlock {
    data class Body(val text: String, val quote: Boolean = false) : ReplyBlock
    data class Code(val language: String, val source: String) : ReplyBlock
    data class Table(val rows: List<List<String>>) : ReplyBlock
}

private val dividerCell = Regex(":?-{3,}:?")
private val inline = Regex("""`[^`\n]+`|\*\*[^*\n]+\*\*""")

/** Read-only subset. No URL resolution, HTML interpretation or external content. */
internal fun parseReply(raw: String): List<ReplyBlock> {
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
        when {
            current.isBlank() -> i++
            current.startsWith("```") -> {
                val start = ++i
                while (i < lines.size && line(i).trimEnd() != "```") i++
                if (i == lines.size) {
                    blocks += ReplyBlock.Body(lines.drop(start - 1).joinToString("\n"))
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
                    !line(i).startsWith("```") && !table(i)) i++
                blocks += ReplyBlock.Body(lines.subList(start, i).joinToString("\n"))
            }
        }
    }
    return blocks
}

@Composable private fun styled(raw: String): AnnotatedString {
    val background = fill
    return remember(raw, background) {
        buildAnnotatedString {
            var offset = 0
            for (match in inline.findAll(raw)) {
                append(raw.substring(offset, match.range.first))
                if (match.value.startsWith("`")) withStyle(SpanStyle(fontFamily = FontFamily.Monospace,
                        background = background, fontSize = 14.sp)) { append(match.value.drop(1).dropLast(1)) }
                else withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(match.value.drop(2).dropLast(2)) }
                offset = match.range.last + 1
            }
            append(raw.substring(offset))
        }
    }
}

@Suppress("DEPRECATION")
@Composable private fun Copy(label: String, raw: String) {
    val clipboard = LocalClipboardManager.current
    Text(label, Modifier.clickable { clipboard.setText(AnnotatedString(raw)) }.padding(vertical = 8.dp),
        color = muted, fontSize = 12.sp)
}

@Composable internal fun RichReply(raw: String, streaming: Boolean = false) {
    if (streaming) {
        SelectionContainer { Text(raw.trimStart('\n', '\r'), fontSize = 16.sp, lineHeight = 24.sp) }
        return
    }
    val blocks = remember(raw) { parseReply(raw) }
    val rule = muted
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        for (block in blocks) when (block) {
            is ReplyBlock.Body -> SelectionContainer {
                val modifier = if (!block.quote) Modifier else Modifier.drawBehind {
                    drawLine(rule, Offset(1.dp.toPx(), 0f), Offset(1.dp.toPx(), size.height), 2.dp.toPx())
                }.padding(start = 12.dp)
                Text(styled(block.text), modifier, fontSize = 16.sp, lineHeight = 24.sp)
            }
            is ReplyBlock.Code -> Column(Modifier.fillMaxWidth().background(fill, RoundedCornerShape(12.dp)).padding(14.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(block.language, Modifier.weight(1f), color = muted, fontSize = 12.sp)
                    Copy(t("Copy code", "复制代码"), block.source)
                }
                SelectionContainer {
                    Text(block.source, Modifier.horizontalScroll(rememberScrollState()), fontSize = 14.sp,
                        lineHeight = 21.sp, fontFamily = FontFamily.Monospace, softWrap = false)
                }
            }
            is ReplyBlock.Table -> {
                val columns = block.rows.first().indices
                val widths = remember(block.rows) {
                    columns.map { c -> (block.rows.maxOf { it[c].length } * 9 + 32).coerceIn(100, 300).dp }
                }
                Column(Modifier.horizontalScroll(rememberScrollState())) {
                    block.rows.forEachIndexed { index, row ->
                        Row {
                            row.forEachIndexed { col, cell ->
                                Text(styled(cell), Modifier.width(widths[col]).padding(12.dp), fontSize = 14.sp,
                                    lineHeight = 20.sp, fontWeight = if (index == 0) FontWeight.SemiBold else FontWeight.Normal)
                            }
                        }
                        HorizontalDivider(Modifier.width(widths.fold(0.dp) { a, b -> a + b }), thickness = .5.dp)
                    }
                }
            }
        }
        if (blocks.any { it !is ReplyBlock.Body || it.quote } || inline.containsMatchIn(raw))
            Copy(t("Copy original", "复制原文"), raw)
    }
}
