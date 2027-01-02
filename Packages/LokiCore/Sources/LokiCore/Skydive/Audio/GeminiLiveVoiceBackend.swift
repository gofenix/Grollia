import Foundation

public actor GeminiLiveVoiceBackend: DuplexVoiceBackend {
    public nonisolated let events: AsyncStream<DuplexVoiceEvent>
    private let sink: AsyncStream<DuplexVoiceEvent>.Continuation
    private let socket: any DuplexWebSocketTransport
    private let keys: any SkydiveKeyStore
    private var screens = ScreenFrameSender()
    private var reader: Task<Void, Never>?
    private var session = UUID()
    private var calls = [String: String]()
    private var cancelled = Set<String>()
    private var discardTurn = false
    private var inTurn = false
    private var input = ""
    private var output = ""

    public init(transport: any DuplexWebSocketTransport = URLSessionDuplexTransport(),
                keyStore: any SkydiveKeyStore = SkydiveKeychainStore()) {
        socket = transport
        keys = keyStore
        (events, sink) = AsyncStream.makeStream()
    }

    public func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) async throws {
        if reader != nil { await disconnect() }
        let key = try voiceKey(keys, .geminiLive)
        let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        var request = URLRequest(url: URL(string: endpoint)!)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        var generation: JSONMap = ["responseModalities": ["AUDIO"]]
        let voice = config.voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !voice.isEmpty {
            generation["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
        }
        let model = config.geminiModel
        var setup: JSONMap = [
            "model": model.hasPrefix("models/") ? model : "models/" + model,
            "generationConfig": generation, "systemInstruction": ["parts": [["text": systemContext]]],
            "inputAudioTranscription": JSONMap(), "outputAudioTranscription": JSONMap()
        ]
        if !tools.isEmpty { setup["tools"] = [["functionDeclarations": try tools.map { try $0.declaration() }]] }
        let payload = try jsonString(["setup": setup])
        session = UUID()
        let token = session
        try await socket.connect(request)
        do { try await socket.send(payload) } catch { await socket.disconnect(); throw error }
        guard token == session else { throw CancellationError() }
        calls.removeAll()
        cancelled.removeAll()
        discardTurn = false
        inTurn = false
        input = ""
        output = ""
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

    private static func media(_ data: Data, field: String, mime: String) throws -> String {
        let chunk = ["mimeType": mime, "data": data.base64EncodedString()]
        // Gemini Live can acknowledge setup but silently ignore legacy mediaChunks.
        return try jsonString(["realtimeInput": [field: chunk]])
    }

    public func sendAudioChunk(_ pcm16: Data, sampleRate: Int) async throws {
        guard sampleRate == 16000, pcm16.count.isMultiple(of: 2) else { throw VoiceError.audioFormat }
        try await socket.send(Self.media(pcm16, field: "audio", mime: "audio/pcm;rate=16000"))
    }

    public func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) async throws {
        let token = session
        try await screens.send(observationID) { [socket, weak self] in
            try await socket.send(Self.media(jpegData, field: "video", mime: "image/jpeg"))
            if let summary {
                try await self?.sendSummary(summary, observationID: observationID, token: token)
            }
        }
    }

    private func sendSummary(_ summary: String, observationID: UInt64, token: UUID) async throws {
        guard session == token else { return }
        try await sendTextContext("Observation \(observationID) \(summary)", triggerResponse: false)
    }

    public func sendTextContext(_ text: String, triggerResponse: Bool) async throws {
        let turn: JSONMap = ["role": "user", "parts": [["text": text]]]
        let content: JSONMap = ["turns": [turn], "turnComplete": triggerResponse]
        try await socket.send(jsonString(["clientContent": content]))
    }

    public func sendToolResult(callID: String, outputJSON: String) async throws {
        guard let name = calls.removeValue(forKey: callID) else { return }
        let response = (try? parseMap(outputJSON)) ?? ["result": outputJSON]
        let result: JSONMap = ["id": callID, "name": name, "response": response]
        try await socket.send(jsonString(["toolResponse": ["functionResponses": [result]]]))
    }

    public func cancelAndTruncate(itemID: String?, audioEndMs: Int) {
        // Live has no response IDs or item truncation. Fence active output until its ordered boundary.
        discardTurn = inTurn
        invalidateCalls()
        output = ""
    }

    private func invalidateCalls() {
        cancelled.formUnion(calls.keys)
        calls.removeAll()
    }

    private func handle(_ frame: Result<String, VoiceSocketClosed>, token: UUID) {
        guard token == session else { return }
        let text: String
        switch frame {
        case .success(let value): text = value
        case .failure(let close): sink.yield(.disconnected(close.reason)); return
        }
        guard let map = try? parseMap(text) else { sink.yield(.error("Invalid Live frame")); return }
        if map["setupComplete"] != nil { sink.yield(.connected) }
        if let error = map["error"] as? JSONMap { sink.yield(.error(error["message"] as? String ?? "Live error")) }
        if let ids = (map["toolCallCancellation"] as? JSONMap)?["ids"] as? [String] {
            cancelled.formUnion(ids)
            for id in ids { calls[id] = nil }
        }
        let content = map["serverContent"] as? JSONMap ?? [:]
        if let text = (content["inputTranscription"] as? JSONMap)?["text"] as? String {
            input += text
            sink.yield(.userTranscriptDelta(text))
        }
        let interrupted = content["interrupted"] as? Bool == true
        if interrupted {
            invalidateCalls()
            output = ""
        }
        if !discardTurn && !interrupted {
            let parts = (content["modelTurn"] as? JSONMap)?["parts"] as? [JSONMap] ?? []
            for part in parts {
                inTurn = true
                if let blob = part["inlineData"] as? JSONMap, let encoded = blob["data"] as? String,
                   let pcm = Data(base64Encoded: encoded) {
                    let mime = blob["mimeType"] as? String ?? ""
                    let rate = Int(mime.components(separatedBy: "rate=").last ?? "") ?? 24000
                    sink.yield(.agentAudioDelta(pcm16: pcm, sampleRate: rate, itemID: nil))
                }
                if let text = part["text"] as? String, part["thought"] as? Bool != true { emit(text) }
            }
            if let text = (content["outputTranscription"] as? JSONMap)?["text"] as? String { emit(text) }
            for call in (map["toolCall"] as? JSONMap)?["functionCalls"] as? [JSONMap] ?? [] {
                guard let id = call["id"] as? String, let name = call["name"] as? String,
                      !cancelled.contains(id), calls[id] == nil,
                      let args = try? jsonString(call["args"] as? JSONMap ?? [:]) else { continue }
                inTurn = true
                calls[id] = name
                sink.yield(.toolCall(callID: id, name: name, argumentsJSON: args))
            }
        }
        if interrupted || content["turnComplete"] as? Bool == true {
            if !input.isEmpty { sink.yield(.userTranscriptFinal(input)) }
            if !output.isEmpty { sink.yield(.agentTranscriptFinal(output)) }
            sink.yield(interrupted ? .serverInterrupted : .turnComplete)
            input = ""
            output = ""
            inTurn = false
            discardTurn = false
        }
    }

    private func emit(_ text: String) {
        inTurn = true
        output += text
        sink.yield(.agentTranscriptDelta(text))
    }
}
