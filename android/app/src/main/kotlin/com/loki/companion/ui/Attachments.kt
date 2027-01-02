package com.loki.companion.ui

import android.util.LruCache
import androidx.compose.foundation.gestures.*
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import java.io.File
import java.security.MessageDigest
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

internal fun prepareImage(source: ImageDecoder.Source): ChatImage {
    val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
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

private fun digest(content: String): String = Base64.getUrlEncoder().withoutPadding()
    .encodeToString(MessageDigest.getInstance("SHA-256").digest(content.encodeToByteArray()))

internal object BitmapPool : LruCache<String, Bitmap>(
    minOf(48L shl 20, Runtime.getRuntime().maxMemory() / 6).toInt()
) {
    override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
}

internal inline fun <T : Any> cachedDecode(key: String, get: (String) -> T?, put: (String, T) -> Unit,
                                          decode: () -> T): T = get(key) ?: decode().also { put(key, it) }

// Prepared images are already downsampled JPEGs. Keep those bytes for zoom, never the camera original.
internal class ThumbnailStore(root: File, private val owner: String) {
    private val directory = File(root, "sent-photos")
    private fun prefix(thread: String, id: String) = digest("$owner/$thread") + "." + digest(id) + "."
    private val validName = Regex("""[\w-]{43}\.[\w-]{43}\.[0-3]\.[\w-]{43}\.jpg""")
    private fun files() = directory.listFiles()?.filter { validName.matches(it.name) }.orEmpty()
    @Volatile private var index = emptyMap<String, List<File>>()

    fun refresh() {
        index = files().sortedBy { it.name }.groupBy { it.name.take(88) }
    }

    fun removeThreads(threads: Set<String>) {
        val keys = threads.map { digest("$owner/$it") }.toSet()
        files().filter { it.name.substringBefore('.') in keys }.forEach { it.delete() }
        refresh()
    }

    fun find(thread: String, id: String) = index[prefix(thread, id)].orEmpty()
    fun save(thread: String, id: String, images: List<ChatImage>) {
        val prefix = prefix(thread, id)
        images.forEachIndexed { i, image ->
            val key = photoKey(image)
            File(directory, "$prefix$i.$key.jpg").atomicWrite(Base64.getDecoder().decode(image.data_base64))
        }
        var size = 0L
        files().sortedByDescending { it.lastModified() }.forEachIndexed { i, file ->
            size += file.length()
            if (i >= 50 || size > 15L * 1024 * 1024) file.delete()
        }
        refresh()
    }
    fun clear() {
        index = emptyMap()
        directory.deleteRecursively()
    }
}

private val hashes = java.util.WeakHashMap<ChatImage, String>()
private fun photoKey(image: ChatImage) = synchronized(hashes) {
    hashes.getOrPut(image) { digest(image.data_base64) }
}

@Composable internal fun Thumbnails(images: List<ChatImage>, files: List<File> = emptyList(), remove: ((Int) -> Unit)? = null) {
    if (images.isEmpty() && files.isEmpty()) return
    val count = if (images.isEmpty()) files.size else images.size
    val preview = remove != null
    val columns = if (preview) count else 2
    Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(5.dp)) {
        (0 until count).chunked(columns).forEach { indices ->
            Row(if (preview) Modifier.horizontalScroll(rememberScrollState()) else Modifier,
                horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                indices.forEach { index ->
                    val image = images.getOrNull(index)
                    val file = files.getOrNull(index)
                    val hash = remember(image, file) { image?.let(::photoKey) ?: requireNotNull(file).name.split('.')[3] }
                    key(index, hash) {
                        val bitmap by produceState(BitmapPool.get(hash)) {
                            if (value == null) value = withContext(Dispatchers.IO) {
                                runCatching {
                                    cachedDecode(hash, BitmapPool::get, { k, v -> BitmapPool.put(k, v) }) {
                                        val bytes = if (image != null) Base64.getDecoder().decode(image.data_base64)
                                        else requireNotNull(file).readBytes().also { file.setLastModified(System.currentTimeMillis()) }
                                        requireNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size))
                                    }
                                }.getOrNull()
                            }
                        }
                        var viewing by remember { mutableStateOf(false) }
                        val edge = when { preview -> 66.dp; count == 1 -> 192.dp; else -> 108.dp }
                        val corner = RoundedCornerShape(if (preview) 15.dp else 19.dp)
                        Box(Modifier.size(edge).clip(corner).background(fill).border(1.dp, lineColor, corner)
                            .clickable(enabled = bitmap != null) { viewing = true }) {
                            bitmap?.let {
                                Image(it.asImageBitmap(), t("Photo", "图片"), Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                                if (viewing) PhotoViewer(it) { viewing = false }
                            }
                            if (remove != null) Box(Modifier.align(Alignment.TopEnd)) {
                                Tool(t("Remove photo", "移除图片"), { remove(index) }) {
                                    Box(Modifier.background(paper, CircleShape).padding(4.dp)) { Symbol(Glyph.Close, 14) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable private fun PhotoViewer(bitmap: Bitmap, close: () -> Unit) {
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    Dialog(close, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        FullScreenWindow()
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            Image(bitmap.asImageBitmap(), t("Photo", "图片"), Modifier.fillMaxSize()
                .pointerInput(Unit) {
                    detectTapGestures(onDoubleTap = {
                        scale = if (scale > 1f) 1f else 2.5f
                        offset = (Offset(size.width / 2f, size.height / 2f) - it) * (scale - 1f)
                    })
                }.pointerInput(Unit) {
                    detectTransformGestures { centroid, pan, zoom, _ ->
                        val next = (scale * zoom).coerceIn(1f, 6f)
                        val center = Offset(size.width / 2f, size.height / 2f)
                        val moved = offset + pan + (offset + center - centroid) * (next / scale - 1f)
                        val bound = center * (next - 1f)
                        offset = Offset(moved.x.coerceIn(-bound.x, bound.x), moved.y.coerceIn(-bound.y, bound.y))
                        scale = next
                    }
                }.graphicsLayer { scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y })
            Box(Modifier.align(Alignment.TopEnd).safeDrawingPadding().padding(12.dp)
                .background(Color.White.copy(alpha = .14f), CircleShape)) {
                Tool(t("Close", "关闭"), close) { Symbol(Glyph.Close, 21, Color.White) }
            }
        }
    }
}
