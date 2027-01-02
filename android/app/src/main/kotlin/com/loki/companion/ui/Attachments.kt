package com.loki.companion.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import com.loki.companion.transport.ChatImage
import kotlinx.coroutines.*
import java.io.ByteArrayOutputStream
import java.util.Base64
import kotlin.math.roundToInt

internal fun dimensions(w: Int, h: Int, limit: Int = 1280): Pair<Int, Int> {
    val ratio = minOf(1.0, limit.toDouble() / maxOf(w, h))
    return maxOf(1, (w * ratio).roundToInt()) to maxOf(1, (h * ratio).roundToInt())
}

internal fun budgetImage(w: Int, h: Int, encode: (Int, Int, Int) -> ByteArray): ChatImage {
    var edge = 1280
    while (edge >= 160) {
        val (width, height) = dimensions(w, h, edge)
        val bytes = encode(width, height, 78)
        if (bytes.size in 1 until 600 * 1024) return ChatImage("photo.jpg", Base64.getEncoder().encodeToString(bytes))
        edge = edge * 3 / 4
    }
    error("Image exceeds budget")
}

internal fun prepareImage(source: ImageDecoder.Source?, camera: Bitmap?): ChatImage {
    val bitmap = camera ?: ImageDecoder.decodeBitmap(requireNotNull(source)) { decoder, info, _ ->
        val (w, h) = dimensions(info.size.width, info.size.height)
        decoder.setTargetSize(w, h)
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
    return budgetImage(bitmap.width, bitmap.height) { w, h, quality ->
        val scaled = Bitmap.createScaledBitmap(bitmap, w, h, true)
        val out = ByteArrayOutputStream()
        check(scaled.compress(Bitmap.CompressFormat.JPEG, quality, out))
        out.toByteArray()
    }
}

@Composable internal fun Thumbnails(images: List<ChatImage>, remove: ((Int) -> Unit)? = null) {
    if (images.isEmpty()) return
    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        images.forEachIndexed { index, image ->
            val bitmap by produceState<Bitmap?>(null, image) {
                value = withContext(Dispatchers.Default) {
                    val bytes = Base64.getDecoder().decode(image.data_base64)
                    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = 4 })
                }
            }
            val edge = if (remove == null) 88.dp else 66.dp
            val ratio = bitmap?.let { it.width.toFloat() / it.height } ?: 1f
            val width = edge * ratio.coerceIn(1f, if (remove == null) 2.5f else 1.5f)
            Box(Modifier.size(width, edge).clip(RoundedCornerShape(14.dp)).background(fill)) {
                bitmap?.let { Image(it.asImageBitmap(), t("Photo", "图片"), Modifier.fillMaxSize(), contentScale = ContentScale.Fit) }
                if (remove != null) Box(Modifier.align(Alignment.TopEnd)) {
                    Tool(t("Remove photo", "移除图片"), { remove(index) }) {
                        Box(Modifier.background(paper, CircleShape).padding(4.dp)) { Symbol(Glyph.Close, 14) }
                    }
                }
            }
        }
    }
}
