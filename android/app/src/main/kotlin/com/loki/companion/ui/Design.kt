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

@Composable internal fun t(en: String, zh: String) =
    if (LocalConfiguration.current.locales[0].language == "zh") zh else en

internal val ink @Composable get() = MaterialTheme.colorScheme.onSurface
internal val muted @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
internal val fill @Composable get() = MaterialTheme.colorScheme.surfaceVariant
internal val paper @Composable get() = MaterialTheme.colorScheme.surface
internal val stopRed = Color(0xffd44343)

@Composable internal fun LokiTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val fg = Color(if (dark) 0xfff3f3f3 else 0xff171717)
    val bg = Color(if (dark) 0xff101010 else 0xffffffff)
    val scheme = (if (dark) darkColorScheme() else lightColorScheme()).copy(
        primary = fg, onPrimary = bg, surface = bg, onSurface = fg, background = bg, onBackground = fg,
        onSurfaceVariant = Color(if (dark) 0xffa6a6a6 else 0xff686868),
        surfaceVariant = Color(if (dark) 0xff232323 else 0xfff4f4f4),
        outlineVariant = Color(if (dark) 0xff333333 else 0xffe7e7e7),
        surfaceTint = bg, secondaryContainer = fg, onSecondaryContainer = bg
    )
    MaterialTheme(scheme) { Surface(Modifier.fillMaxSize(), content = content) }
}

internal enum class Glyph(val commands: String) {
    Waveform("M3 10V14 M7.5 6V18 M12 3V21 M16.5 7V17 M21 10V14"),
    Copy("M9 8H19Q21 8 21 10V19Q21 21 19 21H10Q8 21 8 19V10Q8 8 9 8Z M15 5V4Q15 3 13 3H5Q3 3 3 5V13Q3 15 5 15"),
    Mic("M9 5A3 3 0 0 1 15 5V11A3 3 0 0 1 9 11Z M5 10V11A7 7 0 0 0 19 11V10 M12 18V22"),
    Photo("M3 4H21V20H3Z M3 16L9 10L15 16L18 13L21 16 M15 8H16"),
    Camera("M3 6H8L10 3H14L16 6H21V20H3Z M8 13A4 4 0 1 0 16 13A4 4 0 1 0 8 13"),
    Close("M5 5L19 19 M19 5L5 19"),
    Gear("M10 2H14L15 5L17 6L20 5L22 9L20 11V13L22 15L20 19L17 18L15 19L14 22H10L9 19L7 18L4 19L2 15L4 13V11L2 9L4 5L7 6L9 5Z M9 12A3 3 0 1 0 15 12A3 3 0 1 0 9 12"), Back("M20 12H4 M11 5L4 12L11 19"),
    Send("M12 20V4 M5 11L12 4L19 11"), Plus("M12 4V20 M4 12H20"),
    Next("M9 6L15 12L9 18"), Resume("M6 4L19 12L6 20Z"),
    Desktop("M4 4H20Q22 4 22 6V15Q22 17 20 17H4Q2 17 2 15V6Q2 4 4 4Z M12 17V21 M8 21H16"),
    Access("M10 4A2 2 0 1 1 14 4A2 2 0 1 1 10 4 M3 8L12 10L21 8 M12 10V14 M7 22L12 14L17 22"),
    Layers("M2 8L12 2L22 8L12 14Z M2 13L12 19L22 13"),
    Cursor("M4 3L20 11L13 13L11 20Z M13 13L20 20"),
    Exit("M10 3H4V21H10 M10 12H22 M17 7L22 12L17 17"),
    Task("M3 12A9 9 0 1 1 21 12A9 9 0 1 1 3 12 M12 7V12L16 14"),
    Check("M4 12L9 17L20 6")
}

@Composable internal fun Symbol(icon: Glyph, size: Int = 21, color: Color = ink) {
    val path = remember(icon) { PathParser().parsePathString(icon.commands).toPath() }
    Canvas(Modifier.size(size.dp)) {
        drawContext.canvas.apply {
            save()
            scale(this@Canvas.size.width / 24f, this@Canvas.size.height / 24f)
            drawPath(path, color, style = Stroke(1.8f, cap = StrokeCap.Round, join = StrokeJoin.Round))
            restore()
        }
    }
}

@Composable internal fun Fox() {
    Icon(painterResource(R.drawable.loki), null, Modifier.size(56.dp), tint = ink.copy(alpha = .82f))
}

@Composable internal fun Tool(label: String, action: () -> Unit, content: @Composable () -> Unit) {
    Box(Modifier.size(44.dp).clip(CircleShape).clickable(role = Role.Button, onClick = action)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) { content() }
}

@Composable internal fun ActionButton(label: String, enabled: Boolean = true, action: () -> Unit) {
    Button(action, enabled = enabled, modifier = Modifier.fillMaxWidth().height(52.dp)) {
        Text(label, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable internal fun Field(value: String, hint: String, onValue: (String) -> Unit,
                              keyboard: KeyboardType = KeyboardType.Text, lines: Int = 1,
                              modifier: Modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)
                                  .background(fill, RoundedCornerShape(16.dp)).padding(horizontal = 16.dp)) {
    BasicTextField(value, onValue, modifier.semantics { contentDescription = hint },
        textStyle = TextStyle(color = ink, fontSize = 16.sp, lineHeight = 22.sp),
        keyboardOptions = KeyboardOptions(keyboardType = keyboard), singleLine = lines == 1,
        maxLines = lines, cursorBrush = SolidColor(ink), decorationBox = { inner ->
            Box(contentAlignment = Alignment.CenterStart) {
                if (value.isEmpty()) Text(hint, color = muted, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                inner()
            }
        })
}

@Composable internal fun Item(icon: Glyph, label: String, detail: String = "", action: (() -> Unit)? = null) {
    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp)
        .then(if (action == null) Modifier else Modifier.clickable(onClick = action))
        .padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Symbol(icon)
        Text(label, Modifier.weight(1f), fontSize = 16.sp)
        if (detail.isNotBlank()) Text(detail, color = muted, fontSize = 14.sp)
        if (action != null) Symbol(Glyph.Next, 16, muted)
    }
}

@Composable internal fun Group(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(fill), content = content)
}
