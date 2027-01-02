import Foundation

public enum VoiceError: Error, Sendable {
    case keychain(OSStatus), missingKey, audioFormat, disconnected, invalidPayload, speechUnavailable
}

public struct DuplexToolDefinition: Sendable, Equatable {
    public let name, description, parametersJSON: String
    public init(name: String, description: String, parametersJSON: String = #"{"type":"object","properties":{}}"#) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
    func declaration() throws -> JSONMap {
        ["name": name, "description": description, "parameters": try parseMap(parametersJSON)]
    }
}

public enum DuplexVoiceEvent: Sendable, Equatable {
    case connected, disconnected(String?)
    case userTranscriptDelta(String), userTranscriptFinal(String)
    case agentTranscriptDelta(String), agentTranscriptFinal(String)
    case agentAudioDelta(pcm16: Data, sampleRate: Int, itemID: String?)
    case serverInterrupted
    case toolCall(callID: String, name: String, argumentsJSON: String)
    case error(String)
}

public protocol DuplexVoiceBackend: Sendable {
    var events: AsyncStream<DuplexVoiceEvent> { get }
    func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) async throws
    func disconnect() async
    func sendAudioChunk(_ pcm16: Data, sampleRate: Int) async throws
    func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) async throws
    func sendTextContext(_ text: String, triggerResponse: Bool) async throws
    func cancelAndTruncate(itemID: String?, audioEndMs: Int) async throws
    func sendToolResult(callID: String, outputJSON: String) async throws
}

public protocol DuplexWebSocketTransport: Sendable {
    func connect(_ request: URLRequest) async throws
    func send(_ text: String) async throws
    func receive() async throws -> String
    func disconnect() async
}

public actor URLSessionDuplexTransport: DuplexWebSocketTransport {
    private var socket: URLSessionWebSocketTask?
    public init() {}
    public func connect(_ request: URLRequest) {
        disconnect()
        socket = URLSession.shared.webSocketTask(with: request)
        socket?.resume()
    }
    public func send(_ text: String) async throws {
        guard let socket else { throw VoiceError.disconnected }
        try await socket.send(.string(text))
    }
    public func receive() async throws -> String {
        guard let socket else { throw VoiceError.disconnected }
        switch try await socket.receive() {
        case let .string(text): return text
        case let .data(data): return String(decoding: data, as: UTF8.self)
        @unknown default: throw VoiceError.invalidPayload
        }
    }
    public func disconnect() {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }
}

typealias JSONMap = [String: Any]

func parseMap(_ text: String) throws -> JSONMap {
    guard let value = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONMap
    else { throw VoiceError.invalidPayload }
    return value
}

func jsonString(_ map: JSONMap) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]), as: UTF8.self)
}

func voiceKey(_ store: any SkydiveKeyStore, _ provider: SkydiveVoiceProvider) throws -> String {
    guard let key = try store.key(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !key.isEmpty else { throw VoiceError.missingKey }
    return key
}

func receiveFrames(_ socket: any DuplexWebSocketTransport,
                   handler: @escaping @Sendable (String?) async -> Void) -> Task<Void, Never> {
    Task {
        do {
            while !Task.isCancelled {
                let frame = try await socket.receive()
                try Task.checkCancellation()
                await handler(frame)
            }
        } catch {
            if !Task.isCancelled { await handler(nil) }
        }
    }
}
