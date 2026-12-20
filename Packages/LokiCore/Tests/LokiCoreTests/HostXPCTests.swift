import Foundation
import Testing

@testable import LokiCore

@MainActor @Suite(.serialized) struct HostXPCTests {
  @Test func authenticatedLoopbackReturnsSnapshotAndRejectsForeignPeer() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var configuration = HostConfiguration(
      storeURL: directory.appending(path: "XPC.store"), role: .independent)
    configuration.enforcePeerCodeSigning = false
    let runtime = HostRuntime(configuration: configuration)
    try runtime.start(seed: true, runBackground: false)
    let service = HostXPCService.anonymous(runtime: runtime, configuration: configuration)
    service.resume()
    let endpoint = try #require(service.endpoint)
    let client = HostXPCClient(configuration: configuration)
    try client.connect(endpoint: endpoint)
    let hello = try await client.send(.hello)
    guard case .hello(let payload) = hello else {
      Issue.record("missing hello")
      await runtime.stop()
      return
    }
    #expect(payload.pid == getpid())
    let created = try await client.send(
      .submit(
        WorkspaceCommand(
          body: .createBot(
            name: "XPC Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
            model: "", effort: ""))))
    guard case .command(let result) = created else {
      Issue.record("missing command result")
      await runtime.stop()
      return
    }
    #expect(result.succeeded)
    let snapshot = try await client.send(.handoff)
    guard case .handoff(let handoff) = snapshot else {
      Issue.record("missing handoff")
      await runtime.stop()
      return
    }
    #expect(handoff.catalog.agents.contains { $0.name == "XPC Bot" })
    client.disconnect()

    #expect(
      !HostXPCAuth.allows(
        HostXPCAuth.Peer(pid: 42, identifier: "com.evil.agent", sameProcess: false),
        allowedIdentifiers: configuration.allowedPeerIdentifiers, allowSameProcess: false))
    #expect(
      HostXPCAuth.allows(
        HostXPCAuth.Peer(
          pid: 42, identifier: configuration.appBundleIdentifier, sameProcess: false),
        allowedIdentifiers: configuration.allowedPeerIdentifiers, allowSameProcess: false))
    await runtime.stop()
  }

  @Test func reconnectRecoversSnapshotAfterGap() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var configuration = HostConfiguration(
      storeURL: directory.appending(path: "Reconnect.store"), role: .independent)
    configuration.preferIndependentHost = true
    configuration.enforcePeerCodeSigning = false
    let runtime = HostRuntime(configuration: configuration)
    try runtime.start(seed: true, runBackground: false)
    let service = HostXPCService.anonymous(runtime: runtime, configuration: configuration)
    service.resume()
    let client = HostClient(configuration: configuration)
    try await client.start(endpoint: service.endpoint, seed: false, runBackground: false)
    #expect(client.mode == .remote)
    _ = try await client.submitRemote(
      WorkspaceCommand(
        body: .createBot(
          name: "Reconnect Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
          model: "", effort: "")))
    try await client.reconnect()
    #expect(client.lastHandoff?.catalog.agents.contains { $0.name == "Reconnect Bot" } == true)
    await client.stop()
    await runtime.stop()
  }

  @Test func fallbackOpensInProcessHostWhenRemoteUnavailable() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var configuration = HostConfiguration(
      storeURL: directory.appending(path: "Fallback.store"), role: .client)
    configuration.preferIndependentHost = true
    configuration.enforcePeerCodeSigning = false
    configuration.xpcServiceName = "com.gofenix.Grollia.host.missing-\(UUID().uuidString)"
    let client = HostClient(configuration: configuration)
    try await client.start(seed: true, runBackground: false)
    #expect(client.mode == .fallback)
    #expect(client.runtime?.storeOpened == true)
    #expect(client.runtime?.didAcquireLockBeforeOpen == true)
    await client.stop()
  }

  @Test func loginItemRegistrationStaysOptInAndDisabledByDefault() throws {
    let configuration = HostConfiguration(
      storeURL: URL(filePath: "/tmp/loki-pa-host-unused.store"))
    #expect(!configuration.allowLoginItemRegistration)
    #expect(!configuration.preferIndependentHost)
    let status = HostLoginItem.status(configuration: configuration)
    #expect(!status.allowed)
    #expect(throws: HostError.registrationDisabled) {
      try HostLoginItem.register(configuration: configuration)
    }
    #expect(throws: HostError.self) {
      _ = try HostProcess.runIndependentHost(environment: [:])
    }
  }
}
