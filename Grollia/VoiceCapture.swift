import AppKit
@preconcurrency import AVFoundation
import GrolliaCore
import NaturalLanguage
@preconcurrency import Speech
import SwiftUI

enum VoiceMode: String, Identifiable {
  case dictation, conversation
  var id: Self { self }
}

struct VoiceCapture: View {
  let mode: VoiceMode
  let thread: ChatThread
  let store: SessionStore
  let addToDraft: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var audio = VoiceAudio()
  @State private var sentID: UUID?

  private var reply: Message? {
    guard let sentID else { return nil }
    return thread.messages.first {
      !$0.hidden && $0.role == .assistant && !$0.isWorkerTask && !$0.isWorkerResult
        && $0.sourceMessageIDs?.contains(sentID) == true
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(mode == .dictation ? "Dictate message" : "Voice chat").font(Theme.Typography.h3)
        Spacer()
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if sentID != nil {
        if let reply {
          Text(reply.run?.errorMessage ?? (reply.text.isEmpty ? "Waiting for reply…" : reply.text))
            .font(Theme.Typography.body).lineLimit(5).textSelection(.enabled)
        } else {
          Text("Waiting for reply…").font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
        if let reply, reply.run?.status != .running {
          Button("Speak again", systemImage: "mic") {
            sentID = nil
            Task { await audio.start() }
          }
        }
      } else {
        TextField("Transcript", text: $audio.transcript, axis: .vertical)
          .lineLimit(3...6).disabled(audio.state != .idle)
        if let issue = audio.issue {
          Text(issue).font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
        HStack {
          switch audio.state {
          case .idle:
            Button("Record", systemImage: "mic") { Task { await audio.start() } }
            Spacer()
            Button(mode == .dictation ? "Add to draft" : "Send voice turn") { submit() }
              .disabled(audio.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              .keyboardShortcut(.defaultAction)
          case .starting:
            Text("Preparing microphone…").font(Theme.Typography.meta)
          case .listening:
            Button("Finish recording", systemImage: "stop.circle") { audio.finish() }
            Spacer()
            Text("Listening on this Mac").font(Theme.Typography.meta).foregroundStyle(.secondary)
          case .finishing:
            Text("Finishing transcription…").font(Theme.Typography.meta)
          }
        }
      }
    }
    .padding(16).frame(width: 340)
    .onChange(of: reply?.run?.status) { _, status in
      if status == .completed, let reply { audio.speak(ReplyMarkdown.preview(reply.text, limit: 2_000)) }
    }
    .onDisappear { audio.cancel() }
  }

  private func submit() {
    let transcript = audio.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if mode == .dictation {
      addToDraft(transcript)
      dismiss()
    } else {
      guard store.send(transcript, in: thread, preservingDraft: true) else { return }
      sentID = thread.messages.filter { $0.role == .user }.max { $0.sequence < $1.sequence }?.id
    }
  }
}

@MainActor @Observable private final class VoiceAudio {
  enum State { case idle, starting, listening, finishing }
  var state = State.idle
  var transcript = ""
  var issue: String?
  private let engine = AVAudioEngine()
  private let speaker = AVSpeechSynthesizer()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var recognition: SFSpeechRecognitionTask?
  private var finishTimeout: Task<Void, Never>?
  private var captureID = UUID()
  private var tapped = false

  func start() async {
    guard state == .idle else { return }
    state = .starting
    issue = nil
    speaker.stopSpeaking(at: .immediate)
    let id = UUID()
    captureID = id
    guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
      fail("On-device dictation is unavailable for your current language.")
      return
    }
    let allowed = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
    }
    guard captureID == id, !Task.isCancelled else { return }
    guard allowed else { fail("Allow Speech Recognition for Grollia in System Settings."); return }
    let microphone = await AVCaptureDevice.requestAccess(for: .audio)
    guard captureID == id, !Task.isCancelled else { return }
    guard microphone else { fail("Allow Microphone access for Grollia in System Settings."); return }
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      fail("No microphone input is available.")
      return
    }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = true
    Self.tap(input, format: format, into: request)
    tapped = true
    self.request = request
    do { try engine.start() } catch { fail(error.localizedDescription); return }
    transcript = ""
    state = .listening
    recognition = Self.recognize(recognizer, request: request) { [weak self] text, final, message in
      Task { @MainActor [weak self] in
        guard let self, self.captureID == id else { return }
        if let text { self.transcript = text }
        if final || message != nil {
          if let message, self.transcript.isEmpty { self.issue = message }
          self.stopRecording()
        }
      }
    }
  }

  nonisolated private static func recognize(
    _ recognizer: SFSpeechRecognizer, request: SFSpeechAudioBufferRecognitionRequest,
    update: @escaping @Sendable (String?, Bool, String?) -> Void
  ) -> SFSpeechRecognitionTask {
    recognizer.recognitionTask(with: request) { result, error in
      update(result?.bestTranscription.formattedString, result?.isFinal == true, error?.localizedDescription)
    }
  }

  nonisolated private static func tap(
    _ input: AVAudioInputNode, format: AVAudioFormat, into request: SFSpeechAudioBufferRecognitionRequest
  ) {
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
  }

  func finish() {
    guard state == .listening else { return }
    state = .finishing
    stopInput()
    request?.endAudio()
    finishTimeout = Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      if !Task.isCancelled { stopRecording() }
    }
  }

  func speak(_ text: String) {
    guard !text.isEmpty else { return }
    let utterance = AVSpeechUtterance(string: text)
    if let language = NLLanguageRecognizer.dominantLanguage(for: text) {
      let code = language.rawValue
      utterance.voice = AVSpeechSynthesisVoice.speechVoices().first {
        $0.language == code || $0.language.hasPrefix(code + "-")
      }
    }
    speaker.speak(utterance)
  }

  func cancel() {
    stopRecording()
    speaker.stopSpeaking(at: .immediate)
  }

  private func fail(_ message: String) {
    issue = message
    stopRecording()
  }

  private func stopRecording() {
    captureID = UUID()
    finishTimeout?.cancel()
    finishTimeout = nil
    stopInput()
    recognition?.cancel()
    recognition = nil
    request = nil
    state = .idle
  }

  private func stopInput() {
    if tapped {
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
      tapped = false
    }
  }
}
