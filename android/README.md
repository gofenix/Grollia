# Loki Companion

Build with JDK 17, SDK platform 36 and build tools 35.0.0. Set `ANDROID_HOME` to the SDK directory.

```sh
./gradlew :app:testDebugUnitTest :app:assembleDebug
```

The debug APK is written to `app/build/outputs/apk/debug/app-debug.apk`. The JVM tests use synthetic nodes, the repository’s shared protocol/fixtures and a loopback MockWebServer. They do not connect to a phone.

## Home Lab feed

Enable Home Lab on Mac and explicitly share the direct conversations that should appear on this phone. Select a bot to chat. Tasks and results appear alongside messages. Tap a task for controls or use + to reach Mac control. All chat and task requests specify the thread and local/remote scope. Older hubs require an upgrade for this flow.

The phone requests sync on each Home Lab join and when the Mac returns. The Mac sends the shared catalog, paginated history and live changes. It retains canonical history. Android stores per-thread completion watermarks so the first sync stays quiet and subsequent reconnects can surface new deliveries. The foreground service can display generic notifications when the phone app is in the background and notification permission is enabled. Force-stopped apps catch up when reopened.

## Session behavior

- Start pairing on the Mac. Enter the Hub URL and six-digit code on the phone. Use HTTPS. Debug builds also allow HTTP for trusted local development networks.
- The pairing token, queued outgoing messages and read watermarks are encrypted using Android Keystore. Reopening restores pairing and syncs from Mac. Pending messages use the same request UUID on retry. Removed shares and local/cloud scope changes clear their cached content and pending sends. Unpairing clears the encrypted state. Remote control starts paused on process restore.
- Enable Accessibility and overlay access for phone execution. Grant notification permission for the notification Stop action. Mac control uses a separate target lease. Observe the Mac, select a node, then click it or set its text.
- Stop ends execution in both directions. Resume locally to accept new phone commands. Touch takeover is best effort. A touch during an injected gesture places execution on soft hold because touch-start events lack coordinates. While a modal approval is open, touches go to that dialog, which has its own Stop button.
- Security-sensitive actions are blocked. Other sensitive actions require a local approval and a fresh tree check. Unavailable or held windows return a degraded observation with an error. Empty semantic trees return a successful empty observation. The companion excludes its own windows.
- Unicode input uses accessibility set-text only. Key actions support Back, Home and Recents. Frame capture, IME input and camera QR scanning are unavailable.

Real-device checks remain necessary for window selection, permission handling, OEM touch events, gesture callbacks, overlay placement and foreground service behavior.
