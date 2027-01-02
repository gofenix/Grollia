package com.loki.companion.ui

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.*
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.loki.companion.protocol.Action

class MainActivity : ComponentActivity() {
    private var overlay by mutableStateOf(false)
    override fun onResume() {
        super.onResume()
        overlay = Settings.canDrawOverlays(this)
        Session.foreground?.showOverlay()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 33) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme()) {
                Surface(Modifier.fillMaxSize()) {
                    Column(Modifier.safeDrawingPadding().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        var tab by remember { mutableIntStateOf(0) }
                        Text("Loki Companion", style = MaterialTheme.typography.headlineSmall)
                        Text(Session.status, style = MaterialTheme.typography.bodyMedium)
                        TabRow(tab) {
                            listOf("Pair & Status", "Home Lab", "Control Mac").forEachIndexed { i, label ->
                                Tab(tab == i, { tab = i }, text = { Text(label) })
                            }
                        }
                        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            when (tab) { 0 -> pairing(); 1 -> homeLab(); else -> control() }
                        }
                        if (Session.paired) {
                            if (Session.held) OutlinedButton(Session::resume, Modifier.fillMaxWidth()) { Text("Resume phone control") }
                            Button(Session::stop, Modifier.fillMaxWidth().height(56.dp),
                                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)) {
                                Text("Emergency Stop")
                            }
                        }
                    }
                }
            }
        }
    }

    @Composable private fun pairing() {
        var url by remember { mutableStateOf("") }
        var code by remember { mutableStateOf("") }
        if (!Session.paired) {
            OutlinedTextField(url, { url = it }, Modifier.fillMaxWidth(), label = { Text("Hub URL") },
                placeholder = { Text("https://hub.example.com") }, singleLine = true)
            OutlinedTextField(code, { code = it.filter { ch -> ch in '0'..'9' }.take(6) },
                Modifier.fillMaxWidth(), label = { Text("6-digit code") }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
            Button({ Session.pair(this, url, code) }, enabled = !Session.pairing && url.isNotBlank() && code.length == 6) {
                Text("Pair with Mac")
            }
            Text("QR scanning coming soon", style = MaterialTheme.typography.bodySmall)
        } else {
            Text(Session.mac, style = MaterialTheme.typography.titleMedium)
            OutlinedButton(Session::disconnect) { Text("Revoke pairing") }
        }
        HorizontalDivider()
        Text("Phone access", style = MaterialTheme.typography.titleMedium)
        Text("Accessibility lets your Mac read and control apps. Overlay access shows Stop and local approvals.")
        OutlinedButton({ startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }) {
            Text(if (Session.accessible) "✓ Accessibility enabled" else "Enable Accessibility")
        }
        OutlinedButton({ startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))) }) {
            Text(if (overlay) "✓ Overlay enabled" else "Enable overlay")
        }
    }

    @Composable private fun homeLab() {
        if (!Session.paired) { Text("Pair a Mac to start."); return }
        var text by remember { mutableStateOf("") }
        var error by remember { mutableStateOf(false) }
        fun submit(sent: Boolean) {
            error = !sent
            if (sent) text = ""
        }
        Text("Active Mac conversation", style = MaterialTheme.typography.titleMedium)
        if (Session.reply.isNotEmpty()) Text(Session.reply)
        OutlinedTextField(text, { text = it }, Modifier.fillMaxWidth(), label = { Text("Message or task") })
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button({ submit(Session.homeChat(text)) }, enabled = text.isNotBlank()) { Text("Send") }
            OutlinedButton({ submit(Session.homeJob("start", text = text)) }, enabled = text.isNotBlank()) {
                Text("Start task")
            }
        }
        if (error) Text("Home Lab is offline. Try again when connected.", color = MaterialTheme.colorScheme.error)
        Session.jobs.forEach { job ->
            HorizontalDivider()
            Text("${job.title} · ${job.status}")
            if (job.status in listOf("queued", "running", "waiting", "paused")) {
                val action = if (job.status in listOf("waiting", "paused")) "resume" else "pause"
                Row {
                    TextButton({ error = !Session.homeJob(action, job.id) }) { Text(action.replaceFirstChar { it.uppercase() }) }
                    TextButton({ submit(Session.homeJob("steer", job.id, text)) }, enabled = text.isNotBlank()) { Text("Steer") }
                    TextButton({ error = !Session.homeJob("cancel", job.id) }) { Text("Cancel") }
                }
            }
        }
    }

    @Composable private fun control() {
        var selected by remember(Session.remote) { mutableStateOf<String?>(null) }
        var text by remember { mutableStateOf("") }
        if (!Session.paired) { Text("Pair a Mac to start."); return }
        Button(Session::observeMac) { Text("Observe Mac") }
        val snapshot = Session.remote ?: return
        Text(snapshot.app.ifBlank { Session.mac }, style = MaterialTheme.typography.titleMedium)
        Text(selected?.let { "Target · $it" } ?: "Choose a node below")
        OutlinedTextField(text, { text = it }, label = { Text("Text to set") })
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button({ Session.send(Action("ax.set_text", selected, text)) }, enabled = selected != null) { Text("Set text") }
            OutlinedButton({ Session.send(Action("ax.click", selected)) }, enabled = selected != null) { Text("Click") }
        }
        snapshot.nodes.forEach { node ->
            HorizontalDivider()
            Text("${node.id} · ${node.role}  ${node.label}", Modifier.fillMaxWidth()
                .clickable(enabled = node.enabled) { selected = node.id }.padding(vertical = 12.dp))
        }
    }
}
