package com.loki.companion.voice

import android.content.Context
import android.media.*
import android.os.Build
import android.os.Handler
import android.os.Looper

enum class Output { Speaker, Earpiece, Bluetooth, Wired }

internal fun outputFor(type: Int) = when (type) {
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> Output.Speaker
    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> Output.Earpiece
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLE_HEADSET -> Output.Bluetooth
    AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
    AudioDeviceInfo.TYPE_USB_HEADSET -> Output.Wired
    else -> null
}

internal fun defaultOutput(routes: Set<Output>) =
    listOf(Output.Wired, Output.Bluetooth, Output.Speaker, Output.Earpiece).firstOrNull { it in routes }

// All route changes, including device callbacks, are serialized on Main.
@Suppress("DEPRECATION")
internal class CallAudio(context: Context, private val update: (Output, List<Output>) -> Unit,
                         lostFocus: () -> Unit) {
    private val manager = context.getSystemService(AudioManager::class.java)
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        .setOnAudioFocusChangeListener { if (started && it < 0) lostFocus() }.build()
    private var removeListener: (() -> Unit)? = null
    private var priorMode = 0
    private var priorSpeaker = false
    private var priorSco = false
    private var started = false
    private var selected: Output? = null
    private var lastDevices = emptySet<Int>()
    private val callback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = refresh()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = refresh()
    }
    private fun devices() = (if (Build.VERSION.SDK_INT >= 31) manager.availableCommunicationDevices
        else manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList())
        .mapNotNull { device -> outputFor(device.type)?.let { it to device } }.toMap()

    fun start() {
        priorMode = manager.mode
        priorSpeaker = manager.isSpeakerphoneOn
        priorSco = Build.VERSION.SDK_INT < 31 && manager.isBluetoothScoOn
        check(manager.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
        started = true
        manager.mode = AudioManager.MODE_IN_COMMUNICATION
        manager.registerAudioDeviceCallback(callback, Handler(Looper.getMainLooper()))
        if (Build.VERSION.SDK_INT >= 31) {
            val listener = AudioManager.OnCommunicationDeviceChangedListener { device ->
                if (started && device != null) outputFor(device.type)?.let { actual ->
                    val available = devices().keys.toList()
                    if (actual in available) {
                        selected = actual
                        update(actual, available)
                    }
                }
            }
            manager.addOnCommunicationDeviceChangedListener({ command -> Handler(Looper.getMainLooper()).post(command) }, listener)
            removeListener = { manager.removeOnCommunicationDeviceChangedListener(listener) }
        }
        refresh()
    }

    private fun refresh() {
        if (!started) return
        val devices = devices()
        val ids = devices.values.map { it.id }.toSet()
        if (ids == lastDevices && selected != null) return
        lastDevices = ids
        defaultOutput(devices.keys)?.let { if (!select(it)) select(Output.Speaker) }
    }

    fun select(route: Output): Boolean {
        if (!started) return false
        val devices = devices()
        val device = devices[route] ?: return false
        if (Build.VERSION.SDK_INT >= 31) {
            if (!runCatching { manager.setCommunicationDevice(device) }.getOrDefault(false)) return false
        } else {
            val bluetooth = route == Output.Bluetooth
            if (bluetooth) manager.startBluetoothSco()
            else if (manager.isBluetoothScoOn) manager.stopBluetoothSco()
            manager.isBluetoothScoOn = bluetooth
            manager.isSpeakerphoneOn = route == Output.Speaker
        }
        selected = route
        // On legacy Android wired output overrides the receiver.
        update(route, devices.keys.filterNot {
            Build.VERSION.SDK_INT < 31 && it == Output.Earpiece && Output.Wired in devices
        })
        return true
    }

    fun close() {
        if (!started) return
        started = false
        runCatching { manager.unregisterAudioDeviceCallback(callback) }
        runCatching { removeListener?.invoke() }
        removeListener = null
        if (Build.VERSION.SDK_INT >= 31) runCatching { manager.clearCommunicationDevice() }
        else {
            runCatching {
                if (manager.isBluetoothScoOn != priorSco) {
                    if (priorSco) manager.startBluetoothSco() else manager.stopBluetoothSco()
                    manager.isBluetoothScoOn = priorSco
                }
            }
            runCatching { manager.isSpeakerphoneOn = priorSpeaker }
        }
        runCatching { manager.mode = priorMode }
        manager.abandonAudioFocusRequest(focus)
    }
}
