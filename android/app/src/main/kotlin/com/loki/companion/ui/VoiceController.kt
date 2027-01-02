package com.loki.companion.ui

import android.Manifest
import android.media.*
import com.loki.companion.protocol.str
import com.loki.companion.protocol.uuid
import com.loki.companion.transport.HubChannelClient
import com.loki.companion.voice.rms
import kotlinx.coroutines.*
import android.content.pm.PackageManager
import android.speech.tts.TextToSpeech
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

internal class VoiceController(private val stopSpeech: () -> Unit) {
    var listening by mutableStateOf(false)
        private set
    var transcript by mutableStateOf("")
    var level by mutableFloatStateOf(0f)
    var hint by mutableStateOf("")
    var seconds by mutableIntStateOf(0)
    var recognizing by mutableStateOf(false)
        private set
    private var recording: Job? = null
    private var cancelRequest: (() -> Unit)? = null
    private var done = CompletableDeferred<Unit>()
    var mic: () -> Unit = {}

    fun interrupt() {
        stopSpeech()
        cancel()
    }

    fun cancel() {
        recording?.cancel()
        recording = null
        cancelRequest?.invoke()
        cancelRequest = null
        listening = false
        recognizing = false
        seconds = 0
        transcript = ""
        level = 0f
    }

    fun begin() {
        interrupt()
        hint = ""
        listening = true
        done = CompletableDeferred()
    }

    fun commit() {
        recognizing = true
        done.complete(Unit)
    }

    fun listen(scope: CoroutineScope, error: String, offline: String, draft: (String) -> Unit) {
        begin()
        val hub = Session.hub
        val id = uuid()
        val result = if (Session.macOnline) hub?.beginTranscription(id) else null
        if (hub == null || result == null) {
            cancel()
            hint = offline
            return
        }
        val stop = done
        cancelRequest = { hub.cancelTranscription(id) }
        recording = scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    capture(hub, id, stop, result)
                    ensureActive()
                    if (!result.isCompleted) check(hub.commitTranscription(id))
                }
                val reply = withTimeoutOrNull(60000) { result.await() }
                transcript = reply?.str("text").orEmpty().trim()
                if (transcript.isNotEmpty() && reply?.str("error").isNullOrBlank()) draft(transcript)
                else hint = if (Session.macOnline) error else offline
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                hint = if (Session.macOnline) error else offline
            } finally {
                if (stop === done) {
                    recording = null
                    this@VoiceController.cancel()
                }
            }
        }
    }

    @android.annotation.SuppressLint("MissingPermission")
    private suspend fun capture(hub: HubChannelClient, id: String, stop: Deferred<Unit>, result: Deferred<*>) {
        val mono = AudioFormat.CHANNEL_IN_MONO
        val pcm = AudioFormat.ENCODING_PCM_16BIT
        val size = maxOf(6400, AudioRecord.getMinBufferSize(16000, mono, pcm))
        val record = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, 16000, mono, pcm, size)
        try {
            record.startRecording()
            check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING)
            val chunk = ByteArray(32000)
            var used = 0
            var seq = 0
            while (!stop.isCompleted && !result.isCompleted) {
                currentCoroutineContext().ensureActive()
                val count = record.read(chunk, used, minOf(640, chunk.size - used))
                currentCoroutineContext().ensureActive()
                check(count > 0 && count % 2 == 0)
                val amplitude = (rms(chunk, used, count) * 9).coerceAtMost(1f)
                used += count
                if (used == chunk.size) {
                    check(hub.transcribeChunk(id, seq++, chunk))
                    used = 0
                }
                withContext(Dispatchers.Main) {
                    level += (amplitude - level) * .35f
                    seconds = seq
                }
            }
            currentCoroutineContext().ensureActive()
            if (!result.isCompleted) {
                check(seq > 0 || used > 0)
                if (used > 0) check(hub.transcribeChunk(id, seq, chunk.copyOf(used)))
            }
        } finally {
            record.release()
        }
    }
}

@Composable internal fun rememberVoice(thread: String, inCall: Boolean, draft: (String) -> Unit): VoiceController {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()
    val offline = t("Connect to your Mac to dictate.", "请连接 Mac 后再听写。")
    val denied = t("Allow microphone access in Settings.", "请在设置中允许麦克风访问。")
    val error = t("Dictation failed. Check the microphone and Mac ASR.", "听写失败，请检查麦克风和 Mac 语音识别服务。")
    val unavailable = t("Read-aloud unavailable.", "语音朗读暂不可用。")
    var engine by remember { mutableStateOf<TextToSpeech?>(null) }
    val voice = remember { VoiceController { engine?.stop() } }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        if (it) voice.listen(scope, error, offline, draft) else voice.hint = denied
    }
    SideEffect {
        voice.mic = {
            voice.interrupt()
            when {
                !Session.macOnline -> voice.hint = offline
                context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED ->
                    permission.launch(Manifest.permission.RECORD_AUDIO)
                else -> voice.listen(scope, error, offline, draft)
            }
        }
    }
    DisposableEffect(owner) {
        var disposed = false
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) voice.interrupt() }
        owner.lifecycle.addObserver(observer)
        val tts = if (context.chatPrefs.getBoolean(READ_ALOUD, false)) {
            var instance: TextToSpeech? = null
            instance = TextToSpeech(context.applicationContext) { result ->
                if (!disposed) {
                    if (result == TextToSpeech.SUCCESS) engine = instance else voice.hint = unavailable
                }
            }
            instance
        } else null
        onDispose {
            disposed = true
            owner.lifecycle.removeObserver(observer)
            voice.interrupt()
            tts?.shutdown()
        }
    }
    LaunchedEffect(thread, inCall) {
        if (inCall) { voice.interrupt(); return@LaunchedEffect }
        Session.replies.collect { (id, text) ->
            if (thread == id && !voice.listening && Session.visible) {
                engine?.let { tts ->
                    text.chunked(TextToSpeech.getMaxSpeechInputLength()).forEachIndexed { index, part ->
                        tts.speak(part, if (index == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD, null, "$id-$index")
                    }
                }
            }
        }
    }
    return voice
}
