import Foundation

public enum VoiceError: Error, Sendable {
    case microphoneDenied, audioStart(Int), setupRejected(String), monitorUnavailable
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
    case serverInterrupted, turnComplete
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

struct VoiceSocketClosed: Error {
    let reason: String

    init(_ data: Data?, request: URLRequest?) {
        let fallback = "WebSocket closed"
        guard let data, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, let request else { reason = fallback; return }
        let credentials = [request.value(forHTTPHeaderField: "x-goog-api-key"),
                           request.value(forHTTPHeaderField: "Authorization")?.components(separatedBy: " ").last]
        // Never forward an echoed credential or a diagnostic containing authentication fields.
        if credentials.compactMap({ $0 }).contains(where: { !$0.isEmpty && text.contains($0) })
            || text.range(of: #"(?i)authorization|bearer\s|api[-_ ]?key\s*[:=]|[?&]key=|AIza|sk-"#, options: .regularExpression) != nil {
            reason = fallback
        } else {
            reason = text
        }
    }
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
        let message: URLSessionWebSocketTask.Message
        do { message = try await socket.receive() }
        catch { throw VoiceSocketClosed(socket.closeReason, request: socket.originalRequest) }
        switch message {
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
                   handler: @escaping @Sendable (Result<String, VoiceSocketClosed>) async -> Void) -> Task<Void, Never> {
    Task {
        do {
            while !Task.isCancelled {
                let frame = try await socket.receive()
                try Task.checkCancellation()
                await handler(.success(frame))
            }
        } catch {
            if !Task.isCancelled {
                await handler(.failure(error as? VoiceSocketClosed ?? VoiceSocketClosed(nil, request: nil)))
            }
        }
    }
}
