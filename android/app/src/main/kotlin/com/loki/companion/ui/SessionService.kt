package com.loki.companion.ui

import android.app.*
import android.content.Intent
import android.graphics.PixelFormat
import android.os.IBinder
import android.provider.Settings
import android.view.*
import android.widget.Button
import android.widget.LinearLayout
import com.loki.companion.safety.Confirmation
import kotlinx.coroutines.*

internal const val PREVIEW = "showNotificationPreview"
internal const val READ_ALOUD = "readAloud"
internal val android.content.Context.chatPrefs get() = getSharedPreferences("chat", 0)

internal fun notificationText(botName: String?, preview: String?, show: Boolean, chinese: Boolean = true): Pair<String, String> {
    val body = if (show) singleLinePreview(preview.orEmpty()) else ""
    val end = body.offsetByCodePoints(0, minOf(120, body.codePointCount(0, body.length)))
    return botName?.trim().orEmpty().ifBlank { "Loki" } to body.take(end).ifBlank {
        if (chinese) "你收到了一条新消息" else "You received a new message"
    }
}

class SessionService : Service() {
    private var overlay: LinearLayout? = null
    private var resumeButton: Button? = null
    fun updateHold() {
        resumeButton?.post { resumeButton?.visibility = if (Session.held) View.VISIBLE else View.GONE }
    }
    @Volatile var modal = false
        private set
    private var dialog: AlertDialog? = null
    private val windows get() = getSystemService(WindowManager::class.java)
    override fun onBind(intent: Intent): IBinder? = null
    override fun onCreate() {
        super.onCreate()
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("session", "Remote control", NotificationManager.IMPORTANCE_LOW))
        val stop = PendingIntent.getService(this, 1, Intent(this, SessionService::class.java).setAction("stop"),
            PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        startForeground(1, Notification.Builder(this, "session")
            .setContentTitle("Loki · paired session").setContentText("Open companion to manage access")
            .setSmallIcon(android.R.drawable.ic_lock_lock).setOngoing(true).setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build()).build())
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("messages", if (chinese) "消息" else "Messages", NotificationManager.IMPORTANCE_DEFAULT))
        Session.foreground = this
        showOverlay()
    }
    private val chinese get() = resources.configuration.locales[0].language == "zh"

    fun notifyMessage(thread: String, botName: String?, preview: String?) {
        val manager = getSystemService(NotificationManager::class.java)
        if (!manager.areNotificationsEnabled()) return
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            action = "open.$thread"
            putExtra("openThread", thread)
        }
        val open = PendingIntent.getActivity(this, thread.hashCode(), intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val (title, body) = notificationText(botName, preview, chatPrefs.getBoolean(PREVIEW, true), chinese)
        val public = Notification.Builder(this, "messages")
            .setSmallIcon(com.loki.companion.R.drawable.loki)
            .setContentTitle("Loki")
            .setContentText(notificationText(null, null, false, chinese).second).build()
        val notification = Notification.Builder(this, "messages")
            .setSmallIcon(com.loki.companion.R.drawable.loki)
            .setContentTitle(title).setContentText(body)
            .setPublicVersion(public)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open).setAutoCancel(true).build()
        runCatching { manager.notify(thread, 2, notification) }
    }

    fun clearNotifications() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.activeNotifications.filter { it.id == 2 }.forEach { manager.cancel(it.tag, it.id) }
    }

    fun showOverlay() {
        if (Session.visible) {
            overlay?.let { windows.removeView(it) }
            overlay = null
            resumeButton = null
            return
        }
        if (!Settings.canDrawOverlays(this) || overlay != null) return
        val button = Button(this).apply {
            text = "Stop Loki"
            filterTouchesWhenObscured = true
            setOnClickListener { Session.stop() }
        }
        val params = WindowManager.LayoutParams(-2, -2, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE, PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.END
        }
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(button)
            resumeButton = Button(this@SessionService).apply {
                text = "Resume"
                filterTouchesWhenObscured = true
                visibility = if (Session.held) View.VISIBLE else View.GONE
                setOnClickListener { Session.resume() }
            }
            addView(resumeButton)
        }
        runCatching { windows.addView(panel, params); overlay = panel }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "stop") Session.stop()
        Session.restore(this)
        return START_STICKY
    }

    suspend fun confirm(request: Confirmation): Boolean = withContext(Dispatchers.Main) {
        if (!Settings.canDrawOverlays(this@SessionService)) return@withContext false
        val answer = CompletableDeferred<Boolean>()
        val prompt = AlertDialog.Builder(this@SessionService, android.R.style.Theme_Material_Light_Dialog_Alert)
            .setTitle("Approve ${request.assessment.risk}?")
            .setMessage(request.assessment.summary)
            .setPositiveButton("Approve") { _, _ -> answer.complete(true) }
            .setNegativeButton("Cancel") { _, _ -> answer.complete(false) }
            .setNeutralButton("Stop Loki") { _, _ -> Session.stop() }
            .setOnDismissListener { answer.complete(false) }.create()
        prompt.window?.apply {
            setType(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY)
            addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        try {
            dialog = prompt
            prompt.show()
            prompt.getButton(AlertDialog.BUTTON_POSITIVE).filterTouchesWhenObscured = true
            // This touch-modal window consumes all input, including outside taps (cancel).
            modal = true
            withTimeoutOrNull(20_000) { answer.await() } ?: false
        } finally {
            modal = false
            prompt.dismiss()
            dialog = null
        }
    }

    override fun onDestroy() {
        dialog?.dismiss()
        overlay?.let { runCatching { windows.removeView(it) } }
        Session.foreground = null
        if (Session.paired) Session.stop()
        super.onDestroy()
    }
}
