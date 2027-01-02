package com.loki.companion.ui

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.*
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import android.view.TextureView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.google.zxing.*
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.net.URI
import java.net.URLDecoder

internal fun parsePairingQr(raw: String): Pair<String, String>? = runCatching {
    require(raw.length <= 4096)
    val uri = URI(raw)
    require(uri.scheme == "loki" && uri.rawAuthority == "pair" && uri.path.isEmpty() && uri.fragment == null)
    val query = uri.rawQuery.split('&').groupBy { it.substringBefore('=') }
    fun field(name: String) = URLDecoder.decode(query.getValue(name).single().substringAfter('=', ""), "UTF-8")
    val address = field("url")
    val target = URI(address)
    require(target.scheme in listOf("https", "http") && target.host != null && target.userInfo == null)
    require(target.port == -1 || target.port in 1..65535)
    require(target.fragment == null && target.query == null)
    address to field("code").also { require(it.matches(Regex("[0-9]{6}"))) }
}.getOrNull()

internal fun decodePairingQr(bytes: ByteArray, stride: Int, width: Int, height: Int): Pair<String, String>? {
    val luminance = PlanarYUVLuminanceSource(bytes, stride, height, 0, 0, width, height, false)
    return try {
        parsePairingQr(QRCodeReader().decode(BinaryBitmap(HybridBinarizer(luminance))).text)
    } catch (_: ReaderException) {
        null
    }
}

@Composable internal fun QrScanner(onClose: () -> Unit, onFailure: () -> Unit, onPair: (Pair<String, String>) -> Unit) {
    Dialog(onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
            AndroidView(factory = { context ->
                TextureView(context).apply {
                    surfaceTextureListener = ScanCamera(this, onFailure, onPair)
                }
            }, modifier = Modifier.fillMaxWidth().aspectRatio(3f / 4f))
            Box(Modifier.fillMaxWidth(.72f).aspectRatio(1f).border(1.dp, Color.White, RoundedCornerShape(20.dp)))
            Text(t("Scan the Home Lab QR code", "扫描 Home Lab 配对码"),
                Modifier.align(Alignment.BottomCenter).safeDrawingPadding().padding(24.dp), color = Color.White)
            Box(Modifier.align(Alignment.TopEnd).safeDrawingPadding().padding(12.dp)) {
                Tool(t("Close", "关闭"), onClose) { Symbol(Glyph.Close, color = Color.White) }
            }
        }
    }
}

private class ScanCamera(private val view: TextureView, private val failure: () -> Unit,
                         private val pair: (Pair<String, String>) -> Unit) : TextureView.SurfaceTextureListener {
    private var worker: HandlerThread? = null
    private var camera: CameraDevice? = null
    private var reader: ImageReader? = null
    private var preview: Surface? = null
    private var buffer = ByteArray(0)

    @SuppressLint("MissingPermission") // Only mounted after RequestPermission succeeds.
    @Suppress("DEPRECATION")
    override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) {
        val thread = HandlerThread("Loki QR").apply { start() }
        worker = thread
        val handler = Handler(thread.looper)
        fun failed() { if (worker === thread) failure() }
        runCatching {
            val manager = view.context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val id = manager.cameraIdList.firstOrNull {
                manager.getCameraCharacteristics(it)[CameraCharacteristics.LENS_FACING] == CameraCharacteristics.LENS_FACING_BACK
            } ?: manager.cameraIdList.first()
            val config = requireNotNull(manager.getCameraCharacteristics(id)[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP])
            val sizes = config.getOutputSizes(SurfaceTexture::class.java).toSet()
            val size = config.getOutputSizes(ImageFormat.YUV_420_888).filter { it in sizes }
                .minBy { kotlin.math.abs(it.width - 960) + kotlin.math.abs(it.width * 3 - it.height * 4) }
            texture.setDefaultBufferSize(size.width, size.height)
            val screen = Surface(texture).also { preview = it }
            val frames = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 2)
            reader = frames
            frames.setOnImageAvailableListener({ source ->
                val match = runCatching {
                    source.acquireLatestImage()?.use { image ->
                        val y = image.planes[0]
                        if (buffer.size != y.buffer.remaining()) buffer = ByteArray(y.buffer.remaining())
                        y.buffer.get(buffer)
                        decodePairingQr(buffer, y.rowStride, image.width, image.height)
                    }
                }.getOrNull()
                if (match != null) view.post {
                    if (worker === thread) {
                        release()
                        pair(match)
                    }
                }
            }, handler)
            manager.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    if (worker !== thread) return device.close()
                    camera = device
                    val targets = listOf(screen, frames.surface)
                    runCatching {
                        val request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                            targets.forEach(::addTarget)
                        }.build()
                        device.createCaptureSession(targets, object : CameraCaptureSession.StateCallback() {
                            override fun onConfigured(session: CameraCaptureSession) {
                                if (worker !== thread) return session.close()
                                runCatching { session.setRepeatingRequest(request, null, handler) }.onFailure { failed() }
                            }
                            override fun onConfigureFailed(session: CameraCaptureSession) = failed()
                        }, null)
                    }.onFailure { failed() }
                }
                override fun onDisconnected(device: CameraDevice) { device.close(); failed() }
                override fun onError(device: CameraDevice, error: Int) { device.close(); failed() }
            }, null)
        }.onFailure { failed() }
    }

    private fun release() {
        val thread = worker ?: return
        worker = null
        camera?.close()
        val frames = reader
        Handler(thread.looper).post { frames?.close() }
        preview?.release()
        thread.quitSafely()
    }
    override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean { release(); return true }
    override fun onSurfaceTextureUpdated(texture: SurfaceTexture) = Unit
    override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) = Unit
}
