import Foundation

public actor OpenAIRealtimeVoiceBackend: DuplexVoiceBackend {
    public nonisolated let events: AsyncStream<DuplexVoiceEvent>
    private let sink: AsyncStream<DuplexVoiceEvent>.Continuation
    private let socket: any DuplexWebSocketTransport
    private let keys: any SkydiveKeyStore
    private var screens = ScreenFrameSender()
    private var reader: Task<Void, Never>?
    private var session = UUID()
    private var response: String?
    private var invalidResponses = Set<String>()
    private var invalidItems = Set<String>()
    private var calls = Set<String>()
    private var invalidCalls = Set<String>()
    private var seenCalls = Set<String>()
    private var waiting = false

    public init(transport: any DuplexWebSocketTransport = URLSessionDuplexTransport(),
                keyStore: any SkydiveKeyStore = SkydiveKeychainStore()) {
        socket = transport
        keys = keyStore
        (events, sink) = AsyncStream.makeStream()
    }

    public func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) async throws {
        if reader != nil { await disconnect() }
        let key = try voiceKey(keys, .openAIRealtime)
        let url = URL(string: "wss://api.openai.com/v1/realtime")!
            .appending(queryItems: [.init(name: "model", value: config.openAIModel)])
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        let settings: JSONMap = [
            "modalities": ["audio", "text"], "instructions": systemContext,
            "voice": config.voiceName.isEmpty ? "alloy" : config.voiceName,
            "input_audio_format": "pcm16", "output_audio_format": "pcm16",
            "input_audio_transcription": ["model": "gpt-4o-mini-transcribe"],
            "turn_detection": ["type": "server_vad", "interrupt_response": false] as JSONMap,
            "tools": try tools.map { try $0.declaration().merging(["type": "function"]) { _, new in new } }
        ]
        let update = try jsonString(["type": "session.update", "session": settings])
        session = UUID()
        let token = session
        try await socket.connect(request)
        do { try await socket.send(update) } catch { await socket.disconnect(); throw error }
        guard token == session else { throw CancellationError() }
        invalidResponses.removeAll()
        invalidItems.removeAll()
        invalidCalls.removeAll()
        seenCalls.removeAll()
        calls.removeAll()
        response = nil
        waiting = false
        reader = receiveFrames(socket) { [weak self] frame in await self?.handle(frame, token: token) }
    }

    public func disconnect() async {
        session = UUID()
        let previous = screens
        screens = ScreenFrameSender()
        reader?.cancel()
        reader = nil
        await previous.close()
        await socket.disconnect()
        sink.yield(.disconnected(nil))
    }

    public func sendAudioChunk(_ pcm16: Data, sampleRate: Int) async throws {
        guard sampleRate == 24000, pcm16.count.isMultiple(of: 2) else { throw VoiceError.audioFormat }
        try await socket.send(jsonString(["type": "input_audio_buffer.append", "audio": pcm16.base64EncodedString()]))
    }

    private static func message(_ content: [JSONMap]) throws -> String {
        let item: JSONMap = ["type": "message", "role": "user", "content": content]
        return try jsonString(["type": "conversation.item.create", "item": item])
    }

    public func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) async throws {
        try await screens.send(observationID) { [socket] in
            let text = "Observation \(observationID) " + (summary ?? "").prefix(2048)
            let content = [
                ["type": "input_text", "text": text],
                ["type": "input_image", "image_url": "data:image/jpeg;base64," + jpegData.base64EncodedString()]
            ]
            try await socket.send(Self.message(content))
        }
    }

    public func sendTextContext(_ text: String, triggerResponse: Bool) async throws {
        try await socket.send(Self.message([["type": "input_text", "text": text]]))
        if triggerResponse { try await socket.send(#"{"type":"response.create"}"#) }
    }

    public func cancelAndTruncate(itemID: String?, audioEndMs: Int) async throws {
        if let response { invalidResponses.insert(response) }
        if let itemID { invalidItems.insert(itemID) }
        invalidCalls.formUnion(calls)
        calls.removeAll()
        waiting = true
        try await socket.send(#"{"type":"response.cancel"}"#)
        if let itemID {
            try await socket.send(jsonString(["type": "conversation.item.truncate", "item_id": itemID,
                                              "content_index": 0, "audio_end_ms": max(0, audioEndMs)]))
        }
    }

    public func sendToolResult(callID: String, outputJSON: String) async throws {
        guard !invalidCalls.contains(callID), calls.remove(callID) != nil else { return }
        let item = ["type": "function_call_output", "call_id": callID, "output": outputJSON]
        try await socket.send(jsonString(["type": "conversation.item.create", "item": item]))
        if !waiting && !invalidCalls.contains(callID) { try await socket.send(#"{"type":"response.create"}"#) }
    }

    private func handle(_ frame: Result<String, VoiceSocketClosed>, token: UUID) {
        guard token == session else { return }
        let text: String
        switch frame {
        case .success(let value): text = value
        case .failure(let close): sink.yield(.disconnected(close.reason)); return
        }
        guard let map = try? parseMap(text), let type = map["type"] as? String else {
            sink.yield(.error("Invalid Realtime frame"))
            return
        }
        let delta = map["delta"] as? String
        let transcript = map["transcript"] as? String
        switch type {
        case "session.updated": sink.yield(.connected)
        case "error": sink.yield(.error((map["error"] as? JSONMap)?["message"] as? String ?? "Realtime error"))
        case "conversation.item.input_audio_transcription.delta":
            if let delta, !delta.isEmpty { sink.yield(.userTranscriptDelta(delta)) }
        case "conversation.item.input_audio_transcription.completed":
            if let transcript { sink.yield(.userTranscriptFinal(transcript)) }
        default: break
        }
        guard type.hasPrefix("response.") else { return }
        let id = map["response_id"] as? String ?? (map["response"] as? JSONMap)?["id"] as? String
        let item = map["item"] as? JSONMap
        let itemID = map["item_id"] as? String ?? item?["id"] as? String
        let call = map["call_id"] as? String ?? item?["call_id"] as? String
        if let id, invalidResponses.contains(id) {
            if let call { invalidCalls.insert(call) }
            return
        }
        if let itemID, invalidItems.contains(itemID) { return }
        if type == "response.created" { response = id; waiting = false }
        guard !waiting else { return }
        if let id, type != "response.done" { response = id }
        if type == "response.output_item.added", let call { calls.insert(call) }
        switch type {
        case "response.audio.delta", "response.output_audio.delta":
            if let delta, let pcm = Data(base64Encoded: delta) {
                sink.yield(.agentAudioDelta(pcm16: pcm, sampleRate: 24000, itemID: itemID))
            }
        case "response.audio_transcript.delta", "response.output_audio_transcript.delta",
             "response.text.delta", "response.output_text.delta":
            if let delta { sink.yield(.agentTranscriptDelta(delta)) }
        case "response.audio_transcript.done", "response.output_audio_transcript.done",
             "response.text.done", "response.output_text.done":
            if let final = transcript ?? map["text"] as? String { sink.yield(.agentTranscriptFinal(final)) }
        case "response.function_call_arguments.done", "response.output_item.done":
            if let call, let name = map["name"] as? String ?? item?["name"] as? String,
               let arguments = map["arguments"] as? String ?? item?["arguments"] as? String,
               !invalidCalls.contains(call), seenCalls.insert(call).inserted {
                calls.insert(call)
                sink.yield(.toolCall(callID: call, name: name, argumentsJSON: arguments))
            }
        default: break
        }
    }
}

// Both providers share a single-slot image queue per connection. Superseded
// callers return before base64 encoding. Audio never waits on this actor.
actor ScreenFrameSender {
    private var newest: UInt64?
    private var busy = false
    private var closed = false
    private var pending: CheckedContinuation<Bool, Never>?

    func send(_ id: UInt64, write: @Sendable () async throws -> Void) async throws {
        guard !closed, newest.map({ id > $0 }) ?? true else { return }
        newest = id
        if busy {
            let selected = await withCheckedContinuation { next in
                pending?.resume(returning: false)
                pending = next
            }
            guard selected else { return }
        }
        busy = true
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        defer {
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                advance()
            }
        }
        guard !closed, newest == id else { return }
        try Task.checkCancellation()
        try await write()
    }

    private func advance() {
        if let pending {
            self.pending = nil
            pending.resume(returning: true)
        } else {
            busy = false
        }
    }

    func close() {
        closed = true
        pending?.resume(returning: false)
        pending = nil
    }
}
