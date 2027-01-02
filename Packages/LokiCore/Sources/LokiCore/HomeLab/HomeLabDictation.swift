import Foundation

/// Dictation shares the socket with calls, but has its own lifetime and no chat thread.
@MainActor final class HomeLabDictation {
  private final class Request {
    var chunks = [Int: Data]()
    var bytes = 0
    var deadline = ContinuousClock.now
    var expiry: Task<Void, Never>?
    var recognition: Task<Void, Never>?
  }

  private let provider: LocalSpeechDuplexBackend.TranscriberProvider
  private var active = [String: Request]()
  private let timeout: Duration

  init(provider: @escaping LocalSpeechDuplexBackend.TranscriberProvider, timeout: Duration = .seconds(60)) {
    self.provider = provider
    self.timeout = timeout
  }

  func reset() {
    for id in active.keys { cancel(id) }
  }

  private func cancel(_ id: String) {
    let request = active.removeValue(forKey: id)
    request?.expiry?.cancel()
    request?.recognition?.cancel()
  }

  private func refresh(_ id: String, _ request: Request) {
    request.expiry?.cancel()
    let deadline = ContinuousClock.now + timeout
    request.deadline = deadline
    request.expiry = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      if !Task.isCancelled { self?.cancel(id) }
    }
  }

  func receive(_ event: String, _ fields: JSONMap, send: @escaping HomeLabVoiceRelay.Output) async {
    guard let id = fields["request_id"] as? String, id.utf8.count <= 128,
      id.wholeMatch(of: #/[A-Za-z0-9_.:-]+/#) != nil else { return }

    func respond(_ text: String = "", error: String? = nil) async {
      var payload = ["request_id": id, "text": text]
      payload["error"] = error
      try? await send("voice.transcript", JSONEncoder().encode(payload))
    }

    // A busy main actor can receive the next frame before a due timer runs.
    let now = ContinuousClock.now
    for (key, request) in active where request.deadline <= now { cancel(key) }
    if event == "voice.transcribe_cancel" { cancel(id); return }
    guard fields["sample_rate"] as? Int == 16000, active[id]?.recognition == nil else { return }
    switch event {
    case "voice.transcribe_chunk":
      guard let seq = fields["seq"] as? Int, (0...120).contains(seq),
        let encoded = fields["pcm16_base64"] as? String, encoded.utf8.count <= 65536,
        let pcm = Data(base64Encoded: encoded), !pcm.isEmpty, pcm.count.isMultiple(of: 2)
      else { cancel(id); await respond(error: "Invalid audio"); return }
      guard active[id] != nil || active.count < 2 else { await respond(error: "Busy"); return }
      let request = active[id] ?? Request()
      if request.chunks[seq] == pcm { return }
      guard request.chunks[seq] == nil, request.bytes + pcm.count <= 30 * 16000 * 2 else {
        cancel(id)
        await respond(error: "Invalid or oversized audio")
        return
      }
      request.bytes += pcm.count
      request.chunks[seq] = pcm
      active[id] = request
      refresh(id, request)

    case "voice.transcribe_commit":
      guard let request = active[id] else { await respond(error: "Missing audio"); return }
      var pcm = Data(capacity: request.bytes)
      for seq in 0..<request.chunks.count {
        guard let chunk = request.chunks[seq] else {
          cancel(id)
          await respond(error: "Missing audio")
          return
        }
        pcm.append(chunk)
      }
      request.chunks.removeAll()
      refresh(id, request)
      // The MLX worker runs one inference at a time. Don't block the socket reader
      // while it is working, so cancel and call audio still arrive promptly.
      let previous = active.values.compactMap(\.recognition).first
      request.recognition = Task { [weak self, provider] in
        await previous?.value
        guard !Task.isCancelled else { return }
        defer {
          if !Task.isCancelled { self?.active.removeValue(forKey: id)?.expiry?.cancel() }
        }
        do {
          guard let engine = provider(), await engine.isAvailable else { throw VoiceError.speechUnavailable }
          try Task.checkCancellation()
          let text = try await engine.transcribe(pcm16: pcm, sampleRate: 16000)
          try Task.checkCancellation()
          guard text.utf8.count <= 65536 else { throw VoiceError.audioFormat }
          await respond(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
          if !Task.isCancelled { await respond(error: "Transcription unavailable") }
        }
      }
    default: break
    }
  }
}
