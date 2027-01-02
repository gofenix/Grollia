# Loki Companion

Build with JDK 17, SDK platform 36 and build tools 35.0.0. Set `ANDROID_HOME` to the SDK directory.

```sh
./gradlew :app:testDebugUnitTest :app:assembleDebug
```

The debug APK is written to `app/build/outputs/apk/debug/app-debug.apk`. The JVM tests use synthetic nodes, the repository’s shared protocol/fixtures and a loopback MockWebServer. They do not connect to a phone.

## Home Lab feed

Call `HubChannelClient.enableHomeLab` with an event callback to join the Mac feed on the existing socket. The callback receives chat.delta, chat.final, jobs.snapshot and jobs.event. Use `sendChat` or `controlJob` once joined. A true return value means the socket queued the frame. After pairing, chat shows the current phone session’s messages, streamed replies, and task list. Use + for background work or Mac control, and the menu for access settings. It sends messages and task controls to the active direct conversation on the Mac. Run `python3 protocol/live.py` from the repository root to exercise both channels together.

## Session behavior

- Start pairing on the Mac. Enter the Hub URL and six-digit code on the phone. Use HTTPS. Debug builds also allow HTTP for trusted local development networks.
- The pairing token lives in memory. Revoke pairing before closing the session. Process death requires pairing again. Automatic reconnect covers socket loss during a live session.
- Enable Accessibility and overlay access for phone execution. Grant notification permission for the notification Stop action. Mac control uses a separate target lease. Observe the Mac, select a node, then click it or set its text.
- Stop ends execution in both directions. Resume locally to accept new phone commands. Touch takeover is best effort. A touch during an injected gesture places execution on soft hold because touch-start events lack coordinates. While a modal approval is open, touches go to that dialog, which has its own Stop button.
- Security-sensitive actions are blocked. Other sensitive actions require a local approval and a fresh tree check. Unavailable or held windows return a degraded observation with an error. Empty semantic trees return a successful empty observation. The companion excludes its own windows.
- Unicode input uses accessibility set-text only. Key actions support Back, Home and Recents. Frame capture, IME input and camera QR scanning are unavailable.

Real-device checks remain necessary for window selection, permission handling, OEM touch events, gesture callbacks, overlay placement and foreground service behavior.
