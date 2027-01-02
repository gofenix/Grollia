package com.loki.companion.voice

import android.annotation.SuppressLint
import android.media.*
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import com.loki.companion.protocol.str
import com.loki.companion.protocol.uuid
import com.loki.companion.transport.HubChannelClient
import java.util.Base64
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import kotlinx.serialization.json.*
import kotlin.math.*

internal class RingPcmBuffer(private val capacity: Int = 8000) {
    private val bytes = ByteArray(capacity)
    private var next = 0
    private var size = 0
    fun oldestIfFull(count: Int): ByteArray? =
        if (size < capacity) null else ByteArray(count) { bytes[(next + it) % capacity] }

    fun append(frame: ByteArray) {
        for (b in frame) {
            bytes[next] = b
            next = (next + 1) % capacity
        }
        size = min(capacity, size + frame.size)
    }
    fun take(): ByteArray {
        val pcm = ByteArray(size) { bytes[(next + capacity - size + it) % capacity] }
        clear()
        return pcm
    }
    fun clear() { size = 0; next = 0 }
}

internal fun rms(data: ByteArray, offset: Int = 0, length: Int = data.size): Float {
    var sum = 0.0
    for (i in offset until offset + length step 2) {
        val sample = (data[i].toInt() and 255) or (data[i + 1].toInt() shl 8)
        sum += sample.toDouble() * sample
    }
    return if (length == 0) 0f else (sqrt(sum / (length / 2)) / 32768).toFloat()
}

internal class LocalAndroidVad {
    private var consecutive = 0
    private var wasPlaying = false
    fun process(level: Float, playing: Boolean, speaker: Float): Boolean {
        if (playing != wasPlaying) consecutive = 0
        wasPlaying = playing
        val threshold = if (playing) max(.015f, speaker * 1.45f) else .015f
        consecutive = if (level > threshold) consecutive + 1 else 0
        return consecutive == if (playing) 4 else 2
    }
}

// AudioTrack reports rendered frames since the last flush, not bytes written.
// Keep item boundaries even if the provider queues the next item early.
internal class AndroidPlaybackCursor {
    private data class Segment(val item: String?, val start: Long, val level: Float)
    private val queue = ArrayDeque<Segment>()
    private var written = 0L
    private var itemStart = 0L
    private var head = 0L
    var itemId: String? = null
        private set
    var level = 0f
        private set
    val playing get() = head < written
    fun written(item: String?, frames: Int, level: Float) {
        queue.addLast(Segment(item, written, level))
        written += frames
    }
    fun advance(rendered: Long) {
        head = rendered.coerceIn(head, written)
        while (queue.isNotEmpty() && queue.first().start <= head) {
            val segment = queue.removeFirst()
            if (itemId != segment.item) itemStart = segment.start
            itemId = segment.item
            level = segment.level
        }
        if (!playing) level = 0f
    }
    fun playedMs() = ((head - itemStart) / 24).toInt()
}

internal data class Interruption(val itemId: String?, val audioEndMs: Int, val preBufferPcm: ByteArray)

internal class DuplexProcessor {
    val vad = LocalAndroidVad()
    private val opening = RingPcmBuffer()
    var cursor = AndroidPlaybackCursor()
        private set
    var playbackGeneration = 0
        private set
    fun accepts(generation: Int) = generation == playbackGeneration
    fun halt(cut: () -> Unit) {
        cut()
        playbackGeneration++
        cursor = AndroidPlaybackCursor()
        opening.clear()
    }

    // Only retain frames withheld during playback. Sending them again after
    // streaming the same frames live would duplicate the opening syllable.
    fun capture(frame: ByteArray, level: Float, cut: () -> Unit): Interruption? {
        val playing = cursor.playing
        if (playing) opening.append(frame)
        if (!vad.process(level, playing, cursor.level) || !playing) return null
        val played = cursor
        val preBuffer = opening.take()
        halt(cut)
        return Interruption(played.itemId, played.playedMs(), preBuffer)
    }
    // Continue streaming during long replies with exactly one ring of delay.
    // The tail travels either in barge_in or with the first post-playback frame.
    fun outgoing(frame: ByteArray): ByteArray? {
        if (cursor.playing) return opening.oldestIfFull(frame.size)
        val pending = opening.take()
        return if (pending.isEmpty()) frame else pending + frame
    }
    fun clearOpening() = opening.clear()
}

data class VoiceCallState(
    val phase: String = "connecting", val muted: Boolean = false,
    val user: String = "", val agent: String = "", val level: Float = 0f
)

class FullDuplexVoiceEngine(private val hub: HubChannelClient, private val threadId: String) {
    private val session = uuid()
    private val mutable = MutableStateFlow(VoiceCallState())
    val state = mutable.asStateFlow()
    private val dsp = DuplexProcessor()
    private val lock = Any()
    private val incoming = Channel<Pair<String, JsonObject>>(256)
    private val playback = Channel<Pair<Int, JsonObject>>(256)
    private val ready = CompletableDeferred<Unit>()
    private var awaitingHold = false

    fun toggleMute() = synchronized(lock) {
        dsp.clearOpening()
        mutable.update { it.copy(muted = !it.muted) }
    }

    // The sheet owns this suspending call. Leaving composition cancels every
    // child before releasing either native handle.
    suspend fun run() = withContext(Dispatchers.IO) {
        try {
            check(hub.startVoice(session, threadId) { event, data ->
                if (!incoming.trySend(event to data).isSuccess) incoming.close()
            })
            coroutineScope {
                launch {
                    check(withTimeoutOrNull(15000) { ready.await() } != null)
                    audio()
                }
                var userFinal = false
                var agentFinal = false
                for ((event, data) in incoming) {
                    when (event) {
                        "voice.state" -> {
                            val phase = data.str("phase") ?: continue
                            if (phase == "listening") ready.complete(Unit)
                            if (phase == "held") synchronized(lock) {
                                if (!awaitingHold) remoteHold = true
                                awaitingHold = false
                            }
                            mutable.update { it.copy(phase = phase) }
                            if (phase == "error" || phase == "ended") break
                        }
                        "voice.caption" -> {
                            val text = data.str("text").orEmpty()
                            val final = data["final"]?.jsonPrimitive?.boolean == true
                            val user = data.str("role") == "user"
                            mutable.update {
                                val old = if (user) it.user else it.agent
                                val next = if (final || (if (user) userFinal else agentFinal)) text else old + text
                                if (user) it.copy(user = next.takeLast(160)) else it.copy(agent = next.takeLast(160))
                            }
                            if (user) userFinal = final else agentFinal = final
                        }
                        "voice.agent_audio" -> check(playback.trySend(data.getValue("generation").jsonPrimitive.int to data).isSuccess)
                    }
                }
                coroutineContext.cancelChildren()
                check(mutable.value.phase in listOf("error", "ended"))
            }
        } catch (e: CancellationException) {
            if (currentCoroutineContext().isActive) mutable.update { it.copy(phase = "error") } else throw e
        } catch (_: Exception) {
            mutable.update { it.copy(phase = "error") }
        } finally {
            hub.stopVoice(session)
            incoming.cancel()
            playback.cancel()
        }
    }

    private var remoteHold = false

    @SuppressLint("MissingPermission")
    private suspend fun audio() {
        val mono = AudioFormat.CHANNEL_IN_MONO
        val pcm = AudioFormat.ENCODING_PCM_16BIT
        val record = AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, 16000, mono, pcm,
            max(3200, AudioRecord.getMinBufferSize(16000, mono, pcm)))
        var echo: AcousticEchoCanceler? = null
        var noise: NoiseSuppressor? = null
        try {
            check(record.state == AudioRecord.STATE_INITIALIZED)
            echo = runCatching { if (AcousticEchoCanceler.isAvailable()) AcousticEchoCanceler.create(record.audioSessionId) else null }.getOrNull()
            noise = runCatching { if (NoiseSuppressor.isAvailable()) NoiseSuppressor.create(record.audioSessionId) else null }.getOrNull()
            runCatching { echo?.enabled = true }
            runCatching { noise?.enabled = true }
            val track = AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(AudioFormat.Builder().setEncoding(pcm).setSampleRate(24000)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .setBufferSizeInBytes(max(1920, AudioTrack.getMinBufferSize(24000, AudioFormat.CHANNEL_OUT_MONO, pcm)))
                .build()
            try {
                track.play()
                record.startRecording()
                check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING)
                coroutineScope {
                    launch { play(track) }
                    capture(record, track)
                }
            } finally {
                track.release()
            }
        } finally {
            echo?.release()
            noise?.release()
            record.release()
        }
    }

    private suspend fun play(track: AudioTrack) {
        for ((generation, data) in playback) {
            val encoded = data.getValue("pcm16_base64").jsonPrimitive.content
            require(encoded.length <= 65536 && data.getValue("sample_rate").jsonPrimitive.int == 24000)
            val pcm = Base64.getDecoder().decode(encoded)
            require(pcm.size % 2 == 0)
            var offset = 0
            while (offset < pcm.size) {
                currentCoroutineContext().ensureActive()
                val n = synchronized(lock) {
                    if (!dsp.accepts(generation)) return@synchronized null
                    val count = track.write(pcm, offset, min(480, pcm.size - offset), AudioTrack.WRITE_NON_BLOCKING)
                    check(count >= 0)
                    if (count > 0) dsp.cursor.written(data.str("item_id"), count / 2, rms(pcm, offset, count))
                    count
                } ?: break
                if (n == 0) delay(2) else offset += n
            }
        }
    }

    private suspend fun capture(record: AudioRecord, track: AudioTrack) {
        val frame = ByteArray(320)
        fun cut() {
            track.pause()
            dsp.cursor.advance(track.playbackHeadPosition.toLong() and 0xffffffffL)
            track.flush()
            track.play()
        }
        while (currentCoroutineContext().isActive) {
            var offset = 0
            while (offset < frame.size) {
                val count = record.read(frame, offset, frame.size - offset, AudioRecord.READ_BLOCKING)
                check(count > 0)
                offset += count
            }
            val (normal, interruption) = synchronized(lock) {
                if (remoteHold) {
                    dsp.halt(::cut)
                    remoteHold = false
                }
                if (mutable.value.muted) frame.fill(0)
                val mic = rms(frame)
                dsp.cursor.advance(track.playbackHeadPosition.toLong() and 0xffffffffL)
                val volume = (max(mic, dsp.cursor.level) * 5).coerceIn(0f, 1f)
                mutable.update { if (abs(it.level - volume) < .01f) it else it.copy(level = volume) }
                dsp.outgoing(frame) to dsp.capture(frame, mic, ::cut)?.also {
                    awaitingHold = true
                    mutable.update { it.copy(phase = "held") }
                }
            }
            if (interruption != null) onBargeIn(interruption)
            else normal?.let { bytes ->
                check(hub.sendVoice(session, "voice.audio", buildJsonObject {
                    put("sample_rate", 16000)
                    put("pcm16_base64", Base64.getEncoder().encodeToString(bytes))
                }))
            }
        }
    }

    private fun onBargeIn(cut: Interruption) {
        check(hub.sendVoice(session, "voice.barge_in", buildJsonObject {
            cut.itemId?.let { put("item_id", it) }
            put("audio_end_ms", cut.audioEndMs)
            put("pre_buffer_base64", Base64.getEncoder().encodeToString(cut.preBufferPcm))
        }))
    }
}
