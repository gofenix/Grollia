import Foundation

public enum HostClientMode: String, Sendable {
  case inProcess
  case remote
  case fallback
}

/// UI-facing client: remote XPC when opted in, otherwise in-process Host, with reconnect.
@MainActor
public final class HostClient: HostWorkspaceServing {
  public let configuration: HostConfiguration
  public private(set) var mode: HostClientMode = .inProcess
  public private(set) var runtime: HostRuntime?
  public private(set) var lastHandoff: WorkspaceHandoff?
  public private(set) var cursor = WorkspaceCursor()
  private var xpc: HostXPCClient?
  private var reconnectTask: Task<Void, Never>?
  private var endpoint: NSXPCListenerEndpoint?

  public init(configuration: HostConfiguration) {
    self.configuration = configuration
  }

  public func start(
    endpoint: NSXPCListenerEndpoint? = nil, seed: Bool = true, runBackground: Bool = true
  ) async throws {
    self.endpoint = endpoint
    if configuration.preferIndependentHost {
      do {
        try await connectRemote(endpoint: endpoint)
        mode = .remote
        lastHandoff = try await remoteHandoff()
        cursor = lastHandoff?.cursor ?? WorkspaceCursor()
        startReconnectLoop()
        return
      } catch {
        try startFallback(seed: seed, runBackground: runBackground)
        return
      }
    }
    try startInProcess(seed: seed, runBackground: runBackground)
  }

  public func reconnect() async throws {
    if mode == .remote || configuration.preferIndependentHost {
      do {
        try await connectRemote(endpoint: endpoint)
        let recovered = try await recoverRemote(from: cursor)
        lastHandoff = recovered
        cursor = recovered.cursor
        mode = .remote
        return
      } catch {
        if runtime == nil {
          try startFallback(seed: true, runBackground: true)
        }
      }
    }
  }

  public func stop() async {
    reconnectTask?.cancel()
    reconnectTask = nil
    xpc?.disconnect()
    xpc = nil
    if let runtime {
      await runtime.stop()
    }
    runtime = nil
  }

  public func handoff() throws -> WorkspaceHandoff {
    if let lastHandoff, mode == .remote { return lastHandoff }
    guard let runtime else { throw HostError.notOpen }
    let snapshot = try runtime.handoff()
    lastHandoff = snapshot
    cursor = snapshot.cursor
    return snapshot
  }

  public func catalog() throws -> WorkspaceCatalog {
    if mode == .remote, let lastHandoff { return lastHandoff.catalog }
    guard let runtime else { throw HostError.notOpen }
    return try runtime.catalog()
  }

  public func conversation(threadID: UUID) throws -> WorkspaceConversation {
    if mode == .remote, let conversation = lastHandoff?.conversations.first(where: { $0.thread.id == threadID }) {
      return conversation
    }
    guard let runtime else { throw HostError.notOpen }
    return try runtime.conversation(threadID: threadID)
  }

  public func deltas(after cursor: WorkspaceCursor) throws -> WorkspaceDeltaBatch {
    guard let runtime else {
      return WorkspaceDeltaBatch(from: cursor, to: self.cursor, gap: true, deltas: [])
    }
    return try runtime.deltas(after: cursor)
  }

  public func recover(from cursor: WorkspaceCursor) throws -> WorkspaceHandoff {
    if let runtime { return try runtime.recover(from: cursor) }
    if let lastHandoff { return lastHandoff }
    throw HostError.notOpen
  }

  public func submit(_ command: WorkspaceCommand) throws -> WorkspaceCommandResult {
    guard let runtime else { throw HostError.transport("远程 Host 请使用 submitRemote。") }
    return try runtime.submit(command)
  }

  public func submitRemote(_ command: WorkspaceCommand) async throws -> WorkspaceCommandResult {
    if let runtime { return try runtime.submit(command) }
    guard let xpc else { throw HostError.notOpen }
    switch try await xpc.send(.submit(command)) {
    case .command(let result):
      lastHandoff = try await remoteHandoff()
      cursor = lastHandoff?.cursor ?? cursor
      return result
    case .failed(let reason):
      throw HostError.commandRejected(reason)
    default:
      throw HostError.transport("Host 返回了意外响应。")
    }
  }

  public func injectCallback(_ callback: DelegationCallback) async throws {
    if let runtime {
      _ = try runtime.injectCallback(callback)
      lastHandoff = try runtime.handoff()
      cursor = runtime.cursor
      return
    }
    guard let xpc else { throw HostError.notOpen }
    _ = try await xpc.send(.callback(callback))
    lastHandoff = try await remoteHandoff()
    cursor = lastHandoff?.cursor ?? cursor
  }

  private func startInProcess(seed: Bool, runBackground: Bool) throws {
    var configuration = configuration
    configuration.role = .inProcess
    let runtime = HostRuntime(configuration: configuration)
    try runtime.start(seed: seed, runBackground: runBackground)
    self.runtime = runtime
    mode = .inProcess
    lastHandoff = try runtime.handoff()
    cursor = runtime.cursor
  }

  private func startFallback(seed: Bool, runBackground: Bool) throws {
    try startInProcess(seed: seed, runBackground: runBackground)
    mode = .fallback
  }

  private func connectRemote(endpoint: NSXPCListenerEndpoint?) async throws {
    let client = HostXPCClient(configuration: configuration)
    if let endpoint {
      try client.connect(endpoint: endpoint)
    } else {
      try client.connectMachService()
    }
    switch try await client.send(.hello) {
    case .hello(let hello):
      clientHello(hello)
      xpc = client
    case .failed(let reason):
      client.disconnect()
      throw HostError.transport(reason)
    default:
      client.disconnect()
      throw HostError.transport("独立 Host 握手失败。")
    }
  }

  private func clientHello(_ hello: HostHello) {
    cursor = hello.cursor
  }

  private func remoteHandoff() async throws -> WorkspaceHandoff {
    guard let xpc else { throw HostError.notOpen }
    switch try await xpc.send(.handoff) {
    case .handoff(let snapshot):
      return snapshot
    case .failed:
      throw HostError.snapshotUnavailable
    default:
      throw HostError.transport("无法读取远程快照。")
    }
  }

  private func recoverRemote(from cursor: WorkspaceCursor) async throws -> WorkspaceHandoff {
    guard let xpc else { throw HostError.notOpen }
    switch try await xpc.send(.deltas(cursor)) {
    case .deltas(let batch) where batch.gap:
      return try await remoteHandoff()
    case .deltas:
      return try await remoteHandoff()
    default:
      return try await remoteHandoff()
    }
  }

  private func startReconnectLoop() {
    reconnectTask?.cancel()
    reconnectTask = Task { @MainActor [weak self] in
      while let self, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, self.mode == .remote else { continue }
        do {
          _ = try await self.xpc?.send(.hello)
        } catch {
          try? await self.reconnect()
        }
      }
    }
  }
}
