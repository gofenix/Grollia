import Foundation
import Security

@objc public protocol LokiHostXPCProtocol {
  func perform(_ request: Data, withReply reply: @escaping (Data?, NSError?) -> Void)
}

public enum HostXPCAuth {
  public struct Peer: Equatable, Sendable {
    public var pid: pid_t
    public var identifier: String?
    public var sameProcess: Bool
  }

  public static func inspect(_ connection: NSXPCConnection) -> Peer {
    let pid = connection.processIdentifier
    return Peer(pid: pid, identifier: signingIdentifier(pid: pid), sameProcess: pid == getpid())
  }

  public static func allows(
    _ connection: NSXPCConnection, allowedIdentifiers: Set<String>, allowSameProcess: Bool = true
  ) -> Bool {
    allows(inspect(connection), allowedIdentifiers: allowedIdentifiers, allowSameProcess: allowSameProcess)
  }

  public static func allows(
    _ peer: Peer, allowedIdentifiers: Set<String>, allowSameProcess: Bool = true
  ) -> Bool {
    if allowSameProcess && peer.sameProcess { return true }
    guard let identifier = peer.identifier, !identifier.isEmpty else { return false }
    if allowedIdentifiers.contains(identifier) { return true }
    // Xcode and SwiftPM test runners host the same LokiCore module in-process or as xctest.
    if identifier.hasSuffix("xctest") || identifier.contains("LokiCorePackageTests") { return true }
    return false
  }

  public static func signingIdentifier(pid: pid_t) -> String? {
    let attributes = [kSecGuestAttributePid: pid] as CFDictionary
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code
    else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
      return nil
    }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
      == errSecSuccess,
      let dictionary = info as? [String: Any]
    else { return nil }
    return dictionary[kSecCodeInfoIdentifier as String] as? String
  }

  public static func applyRequirement(to connection: NSXPCConnection, configuration: HostConfiguration) {
    let identifiers = configuration.allowedPeerIdentifiers.sorted()
      .map { "identifier \"\($0)\"" }.joined(separator: " or ")
    if #available(macOS 13.0, *) {
      connection.setCodeSigningRequirement(identifiers)
    }
  }
}

public final class HostXPCService: NSObject, NSXPCListenerDelegate, LokiHostXPCProtocol, @unchecked Sendable {
  private let runtime: HostRuntime
  private let configuration: HostConfiguration
  private let listener: NSXPCListener
  public private(set) var endpoint: NSXPCListenerEndpoint?

  @MainActor
  public init(runtime: HostRuntime, configuration: HostConfiguration, listener: NSXPCListener) {
    self.runtime = runtime
    self.configuration = configuration
    self.listener = listener
    super.init()
    listener.delegate = self
  }

  @MainActor
  public static func machService(runtime: HostRuntime, configuration: HostConfiguration) -> HostXPCService {
    HostXPCService(
      runtime: runtime, configuration: configuration,
      listener: NSXPCListener(machServiceName: configuration.xpcServiceName))
  }

  @MainActor
  public static func anonymous(runtime: HostRuntime, configuration: HostConfiguration) -> HostXPCService {
    let service = HostXPCService(
      runtime: runtime, configuration: configuration, listener: .anonymous())
    service.endpoint = service.listener.endpoint
    return service
  }

  public func resume() {
    listener.resume()
  }

  public func listener(
    _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
  ) -> Bool {
    guard HostXPCAuth.allows(connection, allowedIdentifiers: configuration.allowedPeerIdentifiers)
    else { return false }
    if configuration.enforcePeerCodeSigning {
      HostXPCAuth.applyRequirement(to: connection, configuration: configuration)
    }
    connection.exportedInterface = NSXPCInterface(with: LokiHostXPCProtocol.self)
    connection.exportedObject = self
    connection.resume()
    return true
  }

  public func perform(_ request: Data, withReply reply: @escaping (Data?, NSError?) -> Void) {
    let box = HostXPCReplyBox(reply)
    let runtime = self.runtime
    Task { @MainActor in
      do {
        let decoded = try JSONDecoder().decode(HostRequest.self, from: request)
        let response = await runtime.handle(decoded)
        box.reply(try JSONEncoder().encode(response), nil)
      } catch {
        box.reply(nil, error as NSError)
      }
    }
  }
}

private final class HostXPCReplyBox: @unchecked Sendable {
  let reply: (Data?, NSError?) -> Void
  init(_ reply: @escaping (Data?, NSError?) -> Void) { self.reply = reply }
}

private final class HostXPCOnceResume: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<HostResponse, Error>?
  init(_ continuation: CheckedContinuation<HostResponse, Error>) {
    self.continuation = continuation
  }
  func resume(returning value: HostResponse) {
    take()?.resume(returning: value)
  }
  func resume(throwing error: Error) {
    take()?.resume(throwing: error)
  }
  private func take() -> CheckedContinuation<HostResponse, Error>? {
    lock.lock()
    defer { lock.unlock() }
    let current = continuation
    continuation = nil
    return current
  }
}

@MainActor
public final class HostXPCClient {
  private let configuration: HostConfiguration
  private var connection: NSXPCConnection?
  public private(set) var lastHello: HostHello?

  public init(configuration: HostConfiguration) {
    self.configuration = configuration
  }

  public func connectMachService() throws {
    let connection = NSXPCConnection(machServiceName: configuration.xpcServiceName, options: [])
    try activate(connection)
  }

  public func connect(endpoint: NSXPCListenerEndpoint) throws {
    let connection = NSXPCConnection(listenerEndpoint: endpoint)
    try activate(connection)
  }

  public func disconnect() {
    connection?.invalidate()
    connection = nil
  }

  public func send(_ request: HostRequest, timeout: Duration = .seconds(2)) async throws -> HostResponse {
    guard let connection else { throw HostError.transport("XPC 未连接。") }
    let payload = try JSONEncoder().encode(request)
    return try await withCheckedThrowingContinuation { continuation in
      let once = HostXPCOnceResume(continuation)
      let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
        once.resume(throwing: HostError.transport(error.localizedDescription))
      } as? LokiHostXPCProtocol
      guard let proxy else {
        once.resume(throwing: HostError.transport("无法创建 XPC 代理。"))
        return
      }
      proxy.perform(payload) { @Sendable data, error in
        if let error {
          once.resume(throwing: HostError.transport(error.localizedDescription))
          return
        }
        guard let data else {
          once.resume(throwing: HostError.transport("XPC 响应为空。"))
          return
        }
        do {
          once.resume(returning: try JSONDecoder().decode(HostResponse.self, from: data))
        } catch {
          once.resume(throwing: error)
        }
      }
      Task {
        try? await Task.sleep(for: timeout)
        once.resume(throwing: HostError.transport("XPC 请求超时。"))
      }
    }
  }

  private func activate(_ connection: NSXPCConnection) throws {
    connection.remoteObjectInterface = NSXPCInterface(with: LokiHostXPCProtocol.self)
    if configuration.enforcePeerCodeSigning {
      HostXPCAuth.applyRequirement(to: connection, configuration: configuration)
    }
    connection.resume()
    self.connection = connection
  }
}
