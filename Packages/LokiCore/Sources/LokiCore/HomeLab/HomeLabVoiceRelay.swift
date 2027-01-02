import AVFoundation
import Foundation

/// One call per host socket. Authorization is rechecked against the host's live
/// sharing policy, including when a delayed provider response arrives.
@MainActor public final class HomeLabVoiceRelay {
  typealias Output = @Sendable (String, Data) async throws -> Void
  private weak var store: SessionStore?
  private let authorize: @MainActor (UUID) -> Bool
  private let configuration: () -> SkydiveVoiceConfig
  private let factory: (SkydiveVoiceProvider) -> any DuplexVoiceBackend
  private let dictation: HomeLabDictation
  private var call: Call?
  private var listener: Task<Void, Never>?
  private var localReply: Task<Void, Never>?
  typealias Renderer = @MainActor (String, SkydiveVoiceConfig) -> AsyncStream<Data>
  private let renderer: Renderer?
  private var synth: AVSpeechSynthesizer?

  @MainActor private final class Call {
    let id: String
    let threadID, botID: UUID
    let runtime: RuntimeKind
    let backend: any DuplexVoiceBackend
    let config: SkydiveVoiceConfig
    let send: Output
    var generation = 0
    var cancelledItems = Set<String>()
    var speaking = false
    var held = false
    var user, response: String?
    var ready = false
    init(_ id: String, thread: ChatThread, agent: Agent, backend: any DuplexVoiceBackend,
         config: SkydiveVoiceConfig, send: @escaping Output) {
      self.id = id
      threadID = thread.id
      botID = agent.id
      runtime = agent.runtime
      self.backend = backend
      self.config = config
      self.send = send
    }
  }

  public convenience init(store: SessionStore, authorize: @escaping @MainActor (UUID) -> Bool) {
    self.init(store: store, authorize: authorize, configuration: {
      let defaults = UserDefaults.standard.persistentDomain(forName: HostConfiguration.defaultAppBundleIdentifier)
      let data = defaults?["skydive.voice"] as? Data ?? UserDefaults.standard.data(forKey: "skydive.voice")
      return data.flatMap { try? JSONDecoder().decode(SkydiveVoiceConfig.self, from: $0) } ?? .init()
    }, factory: { provider in
      switch provider {
      case .openAIRealtime: OpenAIRealtimeVoiceBackend()
      case .geminiLive: GeminiLiveVoiceBackend()
      case .localSpeech: LocalSpeechDuplexBackend()
      }
    })
  }

  init(store: SessionStore, authorize: @escaping @MainActor (UUID) -> Bool,
       configuration: @escaping () -> SkydiveVoiceConfig,
       renderer: Renderer? = nil,
       transcriber: @escaping LocalSpeechDuplexBackend.TranscriberProvider = {
         LocalSpeechDuplexBackend.defaultTranscriber?()
       },
       factory: @escaping (SkydiveVoiceProvider) -> any DuplexVoiceBackend) {
    self.store = store
    self.authorize = authorize
    self.configuration = configuration
    self.renderer = renderer
    self.dictation = HomeLabDictation(provider: transcriber)
    self.factory = factory
  }

  private func target(_ c: Call) -> ChatThread? {
    guard call === c, authorize(c.threadID), let t = store?.homeLabThread(c.threadID),
      t.agent?.id == c.botID, t.agent?.runtime == c.runtime else { return nil }
    return t
  }

  func receive(_ event: String, data: Data, send: @escaping Output) async {
    guard let p = try? JSONSerialization.jsonObject(with: data) as? JSONMap else { return }
    if event.hasPrefix("voice.transcribe_") {
      await dictation.receive(event, p, send: send)
      return
    }
    guard let id = p["voice_session_id"] as? String, !id.isEmpty else { return }
    if event == "voice.start" {
      await stop()
      guard !Task.isCancelled, p["sample_rate"] as? Int == 16000,
        let raw = p["thread_id"] as? String, let key = UUID(uuidString: raw), authorize(key),
        let thread = store?.homeLabThread(key), let agent = thread.agent else {
        try? await send("voice.state", JSONEncoder().encode(["voice_session_id": id, "phase": "error"]))
        return
      }
      let config = configuration()
      let c = Call(id, thread: thread, agent: agent, backend: factory(config.provider), config: config, send: send)
      call = c
      let tools = agent.runtime == .local ? [] : SkydiveCoordinator.tools.filter { $0.name.hasPrefix("job_") }
      let context = "You are \(agent.name). Reply briefly in the user's language."
      listener = Task { [weak self] in
        do {
          try await self?.state("connecting", c)
          try Task.checkCancellation()
          try await c.backend.connect(config: config, systemContext: context, tools: tools)
          try Task.checkCancellation()
          for await value in c.backend.events {
            guard !Task.isCancelled, let self else { break }
            try await self.consume(value, c)
          }
        } catch {
          // Never expose provider errors (which can contain credentials) over the relay.
          if Task.isCancelled { return }
        }
        if self?.call === c { await self?.stop(phase: "error") }
      }
      return
    }
    guard let c = call, c.id == id else { return }
    if event == "voice.stop" { await stop(); return }
    guard target(c) != nil else { await stop(phase: "error"); return }
    guard c.ready else { return }
    do {
      switch event {
      case "voice.audio":
        guard p["sample_rate"] as? Int == 16000 else { return }
        try await input(p["pcm16_base64"], c)
      case "voice.barge_in":
        guard let ms = p["audio_end_ms"] as? Int, ms >= 0 else { return }
        let item = p["item_id"] as? String
        if let item { c.cancelledItems.insert(item) }
        interrupt(c)
        try await c.backend.cancelAndTruncate(itemID: item, audioEndMs: ms)
        if let opening = p["pre_buffer_base64"] { try await input(opening, c) }
        try await state("held", c)
      default: break
      }
    } catch { if call === c { await stop(phase: "error") } }
  }

  private func interrupt(_ c: Call) {
    c.held = true
    c.generation += 1
    c.speaking = false
    c.user = nil
    c.response = nil
    localReply?.cancel()
    synth?.stopSpeaking(at: .immediate)
    synth = nil
  }

  func disconnect() async {
    dictation.reset()
    await stop()
  }

  public func stop() async { await stop(phase: "ended") }

  private func stop(phase: String) async {
    guard let c = call else { return }
    call = nil
    listener?.cancel()
    listener = nil
    interrupt(c)
    localReply = nil
    await c.backend.disconnect()
    try? await c.send("voice.state", JSONEncoder().encode(["voice_session_id": c.id, "phase": phase]))
  }

  private func input(_ value: Any?, _ c: Call) async throws {
    guard call === c, let encoded = value as? String, encoded.utf8.count <= 65536,
      let pcm = Data(base64Encoded: encoded), !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
    if c.config.provider == .openAIRealtime {
      let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
      let result = Self.convert(samples.count, rate: 16000) { Float(samples[$0]) }
      try await c.backend.sendAudioChunk(result, sampleRate: 24000)
    } else {
      try await c.backend.sendAudioChunk(pcm, sampleRate: 16000)
    }
  }

  nonisolated private static func convert(_ count: Int, rate: Double, sample: (Int) -> Float) -> Data {
    var result = [Int16]()
    for index in 0..<Int(Double(count) * 24000 / rate) {
      let position = Double(index) * rate / 24000
      let i = Int(position)
      let a = sample(i), b = sample(min(i + 1, count - 1))
      result.append(Int16(clamping: Int(a + (b - a) * Float(position - Double(i)))))
    }
    return result.withUnsafeBytes { Data($0) }
  }

  private func emit(_ event: String, _ fields: JSONMap, _ c: Call) async throws {
    guard target(c) != nil else { throw VoiceError.disconnected }
    var payload = fields
    payload["voice_session_id"] = c.id
    try await c.send(event, JSONSerialization.data(withJSONObject: payload))
  }

  private func state(_ phase: String, _ c: Call) async throws {
    try await emit("voice.state", ["phase": phase], c)
  }

  private func audio(_ data: Data, item: String?, generation: Int, _ c: Call) async throws {
    guard generation == c.generation, !data.isEmpty,
      item.map({ !c.cancelledItems.contains($0) }) ?? true else { return }
    if !c.speaking {
      c.held = false
      c.speaking = true
      try await state("speaking", c)
    }
    for offset in stride(from: 0, to: data.count, by: 12000) {
      guard generation == c.generation else { return }
      let chunk = data.dropFirst(offset).prefix(12000)
      var fields: JSONMap = ["pcm16_base64": chunk.base64EncodedString(), "sample_rate": 24000, "generation": generation]
      fields["item_id"] = item
      try await emit("voice.agent_audio", fields, c)
    }
  }

  private func consume(_ event: DuplexVoiceEvent, _ c: Call) async throws {
    guard let thread = target(c), let store else { throw VoiceError.disconnected }
    switch event {
    case .connected:
      c.ready = true
      try await state("listening", c)
    case .disconnected, .error: throw VoiceError.disconnected
    case .turnComplete:
      // Never pair an incomplete Gemini transcript with the next turn.
      c.user = nil
      c.response = nil
      if c.speaking { c.speaking = false; try await state("listening", c) }
    case .serverInterrupted:
      if c.held {
        // A local barge-in already advanced the phone's playback generation.
        c.user = nil
        c.response = nil
      } else if c.speaking || c.config.provider == .geminiLive {
        interrupt(c)
        try await state("held", c)
      }
    case let .agentAudioDelta(data, rate, item):
      guard rate == 24000 else { throw VoiceError.audioFormat }
      try await audio(data, item: item, generation: c.generation, c)
    case let .toolCall(id, name, arguments):
      let output = try job(store, thread, name, arguments)
      try await c.backend.sendToolResult(callID: id, outputJSON: output)
    case .userTranscriptDelta(let text), .agentTranscriptDelta(let text),
         .userTranscriptFinal(let text), .agentTranscriptFinal(let text):
      let user: Bool, final: Bool
      switch event {
      case .userTranscriptDelta: (user, final) = (true, false)
      case .userTranscriptFinal: (user, final) = (true, true)
      case .agentTranscriptDelta: (user, final) = (false, false)
      default: (user, final) = (false, true)
      }
      if final && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if c.config.provider == .localSpeech {
          if user {
            let generation = c.generation
            try await emit("voice.caption", ["role": "user", "text": text, "final": true], c)
            guard target(c) != nil, generation == c.generation else { return }
            reply(text, thread, store, c)
            return
          }
        } else {
          if user { c.user = text } else { c.response = text }
          try persist(c, thread, store)
        }
      }
      try await emit("voice.caption", ["role": user ? "user" : "agent", "text": text, "final": final], c)
      if !user && final { c.speaking = false; try await state("listening", c) }
    }
  }

  private func persist(_ c: Call, _ thread: ChatThread, _ store: SessionStore) throws {
    guard let user = c.user, let response = c.response, let agent = thread.agent else { return }
    let sequence = store.nextSequence(in: thread)
    let input = Message(role: .user, text: user, sequence: sequence)
    input.delivery = .handled
    if agent.runtime == .local { input.senderRuntime = agent.runtime.rawValue }
    let reply = store.newAssistantMessage(in: thread, agent: agent, sequence: sequence + 1)
    reply.senderModel = c.config.provider == .openAIRealtime ? c.config.openAIModel : c.config.geminiModel
    reply.text = response
    reply.sourceMessageIDs = [input.id]
    for message in [input, reply] {
      store.context.insert(message)
      message.thread = thread
    }
    thread.updatedAt = .now
    store.markWorkspaceDirty(catalog: true, threadID: thread.id)
    guard store.save() else { throw VoiceError.disconnected }
    c.user = nil
    c.response = nil
  }

  private func job(_ store: SessionStore, _ thread: ChatThread, _ name: String, _ args: String) throws -> String {
    let rejected = #"{"accepted":false}"#
    guard thread.agent?.runtime != .local, let p = try? parseMap(args) else { return rejected }
    let result: DelegationCommandResult
    if name == "job_list" {
      let jobs = store.colleagueListJobs(in: thread).prefix(20).map {
        ["id": $0.id.uuidString, "status": $0.status.rawValue, "revision": String($0.revision), "goal": String($0.prompt.prefix(160))]
      }
      return try jsonString(["jobs": jobs])
    } else if name == "job_start", let goal = p["goal"] as? String, !goal.isEmpty {
      result = store.colleagueStartJob(goal: goal, in: thread)
    } else {
      guard let raw = p["id"] as? String, let id = UUID(uuidString: raw) else { return rejected }
      let revision = p["expectedRevision"] as? Int
      switch name {
      case "job_steer":
        guard let note = p["note"] as? String else { return rejected }
        result = store.colleagueSteerJob(id: id, note: note, expectedRevision: revision, in: thread)
      case "job_pause": result = store.colleaguePauseJob(id: id, reason: p["reason"] as? String, expectedRevision: revision, in: thread)
      case "job_cancel": result = store.colleagueCancelJob(id: id, expectedRevision: revision, in: thread)
      default: return rejected
      }
    }
    return try jsonString(["accepted": result.accepted, "id": result.snapshot?.id.uuidString ?? "", "reason": result.reason ?? ""])
  }

  // LocalSpeech supplies ASR only. Render the thread's normal reply to PCM
  // instead of speaking it through the Mac's speakers.
  private func reply(_ text: String, _ thread: ChatThread, _ store: SessionStore, _ c: Call) {
    localReply?.cancel()
    synth?.stopSpeaking(at: .immediate)
    let generation = c.generation
    localReply = Task { [weak self] in
      guard let self, !Task.isCancelled, target(c) != nil, generation == c.generation else { return }
      do {
        c.speaking = false
        try await state("thinking", c)
        guard !Task.isCancelled, target(c) != nil, generation == c.generation else { return }
        let response = await store.homeLabSend(text, in: thread, whileConnected: {
          self.target(c) != nil && c.generation == generation
        })
        guard !Task.isCancelled, target(c) != nil, generation == c.generation else { return }
        guard let response else {
          try await state("listening", c)
          return
        }
        let (sentences, queue) = AsyncStream<String>.makeStream()
        defer { queue.finish() }
        let item = response.id.uuidString
        async let playback: Void = render(sentences, item: item, generation: generation, c)
        var chunker = SentenceSpeechChunker()
        var sent = ""
        while true {
          try Task.checkCancellation()
          guard target(c) != nil, generation == c.generation else { return }
          let current = response.text
          let final = response.run?.status != .running
          let delta = current.hasPrefix(sent) ? String(current.dropFirst(sent.count)) : ""
          if final && current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
          if !delta.isEmpty || final {
            try await emit("voice.caption", ["role": "agent", "text": final ? current : delta, "final": final], c)
            try Task.checkCancellation()
            for sentence in chunker.append(delta) { queue.yield(sentence) }
            sent = current
          }
          if final { break }
          try await Task.sleep(for: .milliseconds(50))
        }
        if let tail = chunker.finish() { queue.yield(tail) }
        queue.finish()
        try await playback
        try Task.checkCancellation()
        c.speaking = false
        try await state("listening", c)
      } catch { if !Task.isCancelled && call === c { await stop(phase: "error") } }
    }
  }

  private func render(_ sentences: AsyncStream<String>, item: String, generation: Int, _ c: Call) async throws {
    // AVSpeech can render much faster than real time in ~10 ms callbacks.
    // Give AudioTrack a short lead without flooding the phone's bounded queue.
    let packetBytes = 1920 // 40 ms of mono 24 kHz PCM16
    var playbackEnd = ContinuousClock.now
    func transmit(_ packet: Data) async throws {
      let deadline = playbackEnd - .milliseconds(240)
      if deadline > .now { try await Task.sleep(until: deadline, clock: .continuous) }
      try Task.checkCancellation()
      try await audio(packet, item: item, generation: generation, c)
      playbackEnd = max(playbackEnd, .now) + .microseconds(packet.count * 1_000_000 / 48000)
    }
    for await sentence in sentences {
      try Task.checkCancellation()
      guard target(c) != nil, generation == c.generation else { return }
      let frames = renderer?(sentence, c.config) ?? synthesize(sentence, c.config)
      var pending = Data()
      for await data in frames {
        try Task.checkCancellation()
        pending.append(data)
        while pending.count >= packetBytes {
          try await transmit(Data(pending.prefix(packetBytes)))
          pending.removeFirst(packetBytes)
        }
      }
      if !pending.isEmpty { try await transmit(pending) }
    }
  }

  func synthesize(_ sentence: String, _ config: SkydiveVoiceConfig) -> AsyncStream<Data> {
    let speaker = AVSpeechSynthesizer()
    synth = speaker
    let utterance = AVSpeechUtterance(string: sentence)
    utterance.voice = SpeechVoiceSelector.voice(for: sentence, config: config)
    let (frames, sink) = AsyncStream<Data>.makeStream()
    let identity = ObjectIdentifier(speaker)
    sink.onTermination = { [weak self] _ in
      Task { @MainActor in
        guard let self, let current = self.synth, ObjectIdentifier(current) == identity else { return }
        self.synth = nil
      }
    }
    let converter = SpeechPCMConverter()
    speaker.write(utterance) { @Sendable buffer in
      guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
        if let tail = converter.convert(nil), !tail.isEmpty { sink.yield(tail) }
        sink.finish()
        return
      }
      guard let data = converter.convert(pcm) else { sink.finish(); return }
      if !data.isEmpty { sink.yield(data) }
    }
    return frames
  }
}
