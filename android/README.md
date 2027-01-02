# Loki Companion

Build with JDK 17, SDK platform 36 and build tools 35.0.0. Set `ANDROID_HOME` to the SDK directory.

```sh
./gradlew :app:testDebugUnitTest :app:assembleDebug
```

The debug APK is written to `app/build/outputs/apk/debug/app-debug.apk`. The JVM tests use synthetic nodes, the repository’s shared protocol/fixtures and a loopback MockWebServer. They do not connect to a phone.

## Home Lab feed

Enable Home Lab on Mac and explicitly share the direct conversations that should appear on this phone. Open the menu or swipe right from the middle of the left edge to switch bots, inspect the current connection, change appearance or manage live jobs. Dark is the default. Expand the task strip in a chat to pause, resume, steer or cancel a task. All chat and task requests specify the thread and local/remote scope. Older hubs require an upgrade for this flow.

The phone requests sync on each Home Lab join and when the Mac returns. The Mac sends the shared catalog, paginated history and live changes. It retains canonical history. Android stores per-thread completion watermarks so the first sync stays quiet and subsequent reconnects can surface new deliveries. Background message notifications show the bot name and a short preview by default. Settings can hide the body. The public lock-screen version always uses generic text. Force-stopped apps catch up when reopened.

## Chat input

Tap the microphone on an empty composer to dictate. The app streams 16 kHz mono PCM16 to the paired Mac in one-second chunks. Tap Done to commit the final partial chunk and insert the Mac ASR transcript into the draft. Cancel discards the request. This requires a Hub and Mac supporting voice.transcribe_* and voice.transcript. Only optional read-aloud uses Android text-to-speech.

Tap Voice for a foreground duplex call. Connected headsets take priority, with speakerphone as the default otherwise. Tap the audio control to cycle available call routes. Leaving the call releases the microphone, communication route and audio focus.

Use + to pick an image or take a photo. Each message supports up to four JPEGs (1280 px maximum edge, quality 78, under 600 KiB each). Pending photos share the encrypted outbox, with an 8 MiB total encoded image budget. The app keeps up to 24 recent sent images in memory and up to 50 prepared JPEGs (15 MiB) in its private cache.

## Session behavior

- Start pairing on the Mac. Enter the Hub URL and six-digit code on the phone. Use HTTPS. Debug builds also allow HTTP for trusted local development networks. Pair only with a trusted Hub. The phone saves advertised Hub endpoints, tries LAN first and cycles to Tailscale on connection failure. A network change restarts this selection.
- The pairing token, queued outgoing messages and read watermarks are encrypted using Android Keystore. Reopening restores pairing and syncs from Mac. Pending messages use the same request UUID on retry. Removed shares and local/cloud scope changes clear their cached content and pending sends. Unpairing clears the encrypted state. Remote control starts paused on process restore.
- Enable Accessibility and overlay access for phone execution. Grant notification permission for the notification Stop action. Mac control uses a separate target lease. Observe the Mac, select a node, then click it or set its text.
- Stop ends execution in both directions. Resume locally to accept new phone commands. Touch takeover is best effort. A touch during an injected gesture places execution on soft hold because touch-start events lack coordinates. While a modal approval is open, touches go to that dialog, which has its own Stop button.
- Security-sensitive actions are blocked. Other sensitive actions require a local approval and a fresh tree check. Unavailable or held windows return a degraded observation with an error. Empty semantic trees return a successful empty observation. The companion excludes its own windows.
- Unicode input uses accessibility set-text only. Key actions support Back, Home and Recents. Frame capture, IME input and camera QR scanning are unavailable.

Real-device checks remain necessary for window selection, permission handling, OEM touch events, gesture callbacks, overlay placement and foreground service behavior.
