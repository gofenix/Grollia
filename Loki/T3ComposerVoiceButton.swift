import AppKit
import AVFoundation
import Speech
import SwiftUI

@MainActor @Observable
final class T3VoiceDictationController {
  enum State: Equatable {
    case idle
    case listening(level: CGFloat, partial: String)
    case error(message: String, needsSettings: Bool)
  }

  private(set) var state: State = .idle

  @ObservationIgnored private lazy var recognizer = SFSpeechRecognizer(locale: .current)
  @ObservationIgnored private var engine: AVAudioEngine?
  @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
  @ObservationIgnored private var task: SFSpeechRecognitionTask?
  @ObservationIgnored private var session = 0
  @ObservationIgnored private var lastLevelAt: CFTimeInterval = 0
  @ObservationIgnored private var tapInstalled = false

  func start() {
    switch state {
    case .listening: return
    case .idle, .error: break
    }
    session += 1
    let token = session
    Task { await begin(token: token) }
  }

  func cancel() {
    session += 1
    tearDown()
    state = .idle
  }

  func finish(commit: (String) -> Void) {
    let transcript: String
    if case .listening(_, let partial) = state {
      transcript = partial.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      transcript = ""
    }
    session += 1
    tearDown()
    state = .idle
    if !transcript.isEmpty { commit(transcript) }
  }

  func dismissError() {
    if case .error = state { state = .idle }
  }

  private func begin(token: Int) async {
    guard token == session else { return }
    guard recognizer != nil else {
      state = .error(message: "当前语言暂不支持语音识别", needsSettings: false)
      return
    }
    guard recognizer?.isAvailable == true else {
      state = .error(message: "语音识别暂不可用", needsSettings: false)
      return
    }

    let speech = await requestSpeechAuthorization()
    guard token == session else { return }
    switch speech {
    case .authorized:
      break
    case .denied, .restricted:
      state = .error(message: "需要语音识别权限", needsSettings: true)
      return
    case .notDetermined:
      state = .error(message: "尚未获得语音识别权限", needsSettings: true)
      return
    @unknown default:
      state = .error(message: "语音识别权限未知", needsSettings: true)
      return
    }

    let micGranted = await requestMicrophoneAccess()
    guard token == session else { return }
    guard micGranted else {
      state = .error(message: "需要麦克风权限", needsSettings: true)
      return
    }

    do {
      try startEngine(token: token)
    } catch {
      tearDown()
      state = .error(message: "无法开始听写", needsSettings: false)
    }
  }

  private func startEngine(token: Int) throws {
    tearDown()
    guard let recognizer else {
      throw VoiceFailure.unavailable
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    self.request = request

    let engine = AVAudioEngine()
    self.engine = engine
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw VoiceFailure.unavailable
    }

    let sink = T3VoiceAudioSink(request: request) { [weak self] level in
      Task { @MainActor in
        self?.publishLevel(level, token: token)
      }
    }
    try input.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      sink.consume(buffer)
    }
    tapInstalled = true

    engine.prepare()
    try engine.start()
    state = .listening(level: 0.12, partial: "")

    task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      let partial = result?.bestTranscription.formattedString
      let isFinal = result?.isFinal ?? false
      let nsError = error as NSError?
      Task { @MainActor in
        self?.handleRecognition(partial: partial, isFinal: isFinal, error: nsError, token: token)
      }
    }
  }

  private func handleRecognition(partial: String?, isFinal: Bool, error: NSError?, token: Int) {
    guard token == session else { return }
    if let partial {
      let level: CGFloat
      if case .listening(let current, _) = state { level = current } else { level = 0.12 }
      state = .listening(level: level, partial: partial)
      if isFinal { return }
    }
    if let error {
      if error.domain == "kAFAssistantErrorDomain", error.code == 216 { return }
      tearDown()
      state = .error(message: "听写中断", needsSettings: false)
    }
  }

  private func publishLevel(_ level: CGFloat, token: Int) {
    guard token == session else { return }
    guard case .listening(_, let partial) = state else { return }
    let now = CACurrentMediaTime()
    guard now - lastLevelAt >= 0.05 else { return }
    lastLevelAt = now
    state = .listening(level: level, partial: partial)
  }

  private func tearDown() {
    task?.cancel()
    task = nil
    request?.endAudio()
    request = nil
    if tapInstalled {
      engine?.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    if engine?.isRunning == true { engine?.stop() }
    engine = nil
    lastLevelAt = 0
  }

  private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
    let current = SFSpeechRecognizer.authorizationStatus()
    if current != .notDetermined { return current }
    return await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { status in
        continuation.resume(returning: status)
      }
    }
  }

  private func requestMicrophoneAccess() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      return true
    case .notDetermined:
      return await AVCaptureDevice.requestAccess(for: .audio)
    case .denied, .restricted:
      return false
    @unknown default:
      return false
    }
  }
}

private enum VoiceFailure: Error { case unavailable }

/// Audio-thread sink: copies PCM into the speech request and hops a throttled RMS to MainActor.
private final class T3VoiceAudioSink: @unchecked Sendable {
  private let request: SFSpeechAudioBufferRecognitionRequest
  private let onLevel: @Sendable (CGFloat) -> Void

  init(request: SFSpeechAudioBufferRecognitionRequest, onLevel: @escaping @Sendable (CGFloat) -> Void) {
    self.request = request
    self.onLevel = onLevel
  }

  func consume(_ buffer: AVReadOnlyAudioPCMBuffer) {
    request.append(AVAudioPCMBuffer(copying: buffer))
    onLevel(Self.rms(buffer))
  }

  private static func rms(_ buffer: AVReadOnlyAudioPCMBuffer) -> CGFloat {
    let count = buffer.frameLength
    guard count > 0 else { return 0.08 }
    switch buffer.channelData(0) {
    case .float(let samples):
      var sum: Float = 0
      for sample in samples { sum += sample * sample }
      let rms = sqrt(sum / Float(count))
      return CGFloat(min(1, max(0.08, rms * 9)))
    default:
      return 0.08
    }
  }
}

struct T3ComposerVoiceButton: View {
  var controller: T3VoiceDictationController
  var disabled: Bool = false
  var onCommitTranscript: (String) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      switch controller.state {
      case .idle:
        idleButton
      case .listening(let level, _):
        listeningPill(level: level)
      case .error(let message, let needsSettings):
        errorPill(message: message, needsSettings: needsSettings)
      }
    }
    .gAnimation(Theme.Motion.snappy, value: controller.state)
  }

  private var idleButton: some View {
    Button {
      controller.start()
    } label: {
      Image(systemName: "mic")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(width: 30, height: 30)
        .contentShape(Circle())
    }
    .buttonStyle(QuietHoverStyle(radius: 999))
    .disabled(disabled)
    .help("语音输入")
    .accessibilityLabel("语音输入")
  }

  private func listeningPill(level: CGFloat) -> some View {
    HStack(spacing: 6) {
      Button {
        controller.cancel()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .bold))
          .foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 18, height: 18)
          .contentShape(Circle())
      }
      .buttonStyle(PressableButtonStyle())
      .help("取消听写")
      .accessibilityLabel("取消听写")

      T3VoiceLevelBars(level: level, reduceMotion: reduceMotion)
        .frame(width: 52, height: 16)
        .accessibilityHidden(true)

      Button {
        controller.finish(commit: onCommitTranscript)
      } label: {
        Image(systemName: "checkmark")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(Theme.Palette.success)
          .frame(width: 18, height: 18)
          .contentShape(Circle())
      }
      .buttonStyle(PressableButtonStyle())
      .help("完成听写")
      .accessibilityLabel("完成听写")
    }
    .padding(.horizontal, 6)
    .frame(height: 30)
    .background {
      Capsule()
        .fill(Theme.Palette.composer)
        .glassEffect(.regular.tint(Theme.Palette.glassTint), in: Capsule())
    }
    .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("正在听写")
  }

  private func errorPill(message: String, needsSettings: Bool) -> some View {
    HStack(spacing: 6) {
      Text(message)
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.danger)
        .lineLimit(1)
      if needsSettings {
        Button("设置") { openMicrophoneSettings() }
          .buttonStyle(PressableButtonStyle())
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .help("打开麦克风权限设置")
      }
      Button {
        controller.dismissError()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .bold))
          .foregroundStyle(Theme.Palette.textTertiary)
          .frame(width: 16, height: 16)
      }
      .buttonStyle(PressableButtonStyle())
      .help("关闭")
      .accessibilityLabel("关闭错误")
    }
    .padding(.horizontal, 8)
    .frame(height: 30)
    .background(Theme.Palette.danger.opacity(0.10), in: Capsule())
    .gHairlineBorder(999, color: Theme.Palette.danger.opacity(0.28))
  }

  private func openMicrophoneSettings() {
    let candidates = [
      "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone",
      "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
    ]
    for raw in candidates {
      if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
    }
  }
}

private struct T3VoiceLevelBars: View {
  var level: CGFloat
  var reduceMotion: Bool

  var body: some View {
    SwiftUI.TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 24.0, paused: reduceMotion)) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      HStack(alignment: .center, spacing: 2) {
        ForEach(0..<10, id: \.self) { index in
          Capsule()
            .fill(Theme.Palette.textPrimary.opacity(0.72))
            .frame(width: 2.5, height: barHeight(index: index, time: t))
        }
      }
    }
  }

  private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
    let clamped = min(1, max(0.08, level))
    if reduceMotion { return 4 + clamped * 10 }
    let phase = time * 7.2 + Double(index) * 0.55
    let pulse = 0.55 + 0.45 * sin(phase)
    return 3.5 + CGFloat(pulse) * clamped * 12
  }
}
