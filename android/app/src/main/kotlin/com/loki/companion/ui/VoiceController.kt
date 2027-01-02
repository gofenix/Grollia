package com.loki.companion.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.speech.*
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
    private var recognizer: SpeechRecognizer? = null
    var mic: () -> Unit = {}

    fun interrupt() {
        stopSpeech()
        cancel()
    }

    fun cancel() {
        val old = recognizer
        recognizer = null
        old?.cancel()
        old?.destroy()
        listening = false
        transcript = ""
        level = 0f
    }

    fun begin() {
        interrupt()
        hint = ""
        listening = true
    }

    fun listen(context: android.content.Context, error: String, draft: (String) -> Unit) {
        begin()
        runCatching {
            val engine = SpeechRecognizer.createSpeechRecognizer(context)
            recognizer = engine
            engine.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onEndOfSpeech() {}
                override fun onEvent(eventType: Int, params: Bundle?) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onRmsChanged(rmsdB: Float) {
                    if (engine === recognizer) level = (rmsdB / 10).coerceIn(0f, 1f)
                }
                override fun onError(code: Int) {
                    if (engine !== recognizer) return
                    cancel()
                    hint = error
                }
                override fun onPartialResults(results: Bundle?) {
                    if (engine === recognizer) results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull()?.let { transcript = it }
                }
                override fun onResults(results: Bundle?) {
                    if (engine !== recognizer) return
                    onPartialResults(results)
                    if (transcript.isBlank()) hint = error else draft(transcript)
                    cancel()
                }
            })
            engine.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            })
        }.onFailure { cancel(); hint = error }
    }
}

@Composable internal fun rememberVoice(thread: String, draft: (String) -> Unit): VoiceController {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val missing = t("Speech recognition is unavailable on this device.", "此设备没有可用的语音识别服务。")
    val denied = t("Allow microphone access in Settings.", "请在设置中允许麦克风访问。")
    val error = t("Couldn’t recognize speech. Try again.", "未能识别语音，请重试。")
    val unavailable = t("Read-aloud unavailable.", "语音朗读暂不可用。")
    var engine by remember { mutableStateOf<TextToSpeech?>(null) }
    val voice = remember { VoiceController { engine?.stop() } }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        if (it) voice.listen(context, error, draft) else voice.hint = denied
    }
    SideEffect {
        voice.mic = {
            voice.interrupt()
            when {
                !SpeechRecognizer.isRecognitionAvailable(context) -> voice.hint = missing
                context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED ->
                    permission.launch(Manifest.permission.RECORD_AUDIO)
                else -> voice.listen(context, error, draft)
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
    LaunchedEffect(thread) {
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
