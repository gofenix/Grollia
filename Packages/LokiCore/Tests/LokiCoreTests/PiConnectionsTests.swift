import Foundation
import Testing
@testable import LokiCore

@Suite @MainActor struct PiConnectionsTests {
  @Test func customConnectorRejectsCredentialsAndInsecureRemoteEndpoints() throws {
    for url in ["file:///etc/passwd", "http://example.com/mcp", "https://user:pass@example.com/mcp",
      "https://example.com/mcp?token=secret", "https://example.com/mcp#fragment"]
    {
      #expect(throws: RuntimeFailure.self) { try PiConnector.custom(name: "Example", endpoint: url) }
    }
    let app = try PiConnector.custom(name: "  Local test  ", endpoint: "http://127.0.0.1:8123/mcp")
    #expect(app.name == "Local test")
    #expect(app.category == .custom)
    #expect(app.endpoint.port == 8123)
  }

  @Test func refusesToMutateAnotherClientsNormalizedName() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "mcp.json")
    let original = Data(#"{"mcpServers":{"iori_linear":{"url":"https://another.example/mcp"}}}"#.utf8)
    try original.write(to: file)
    let client = PiConnections(binary: "/usr/bin/false", agentDirectory: root, environment: [:])
    let linear = try #require(PiConnector.catalog.first { $0.name == "Linear" })
    await #expect(throws: RuntimeFailure.self) { try await client.connect(linear) }
    await #expect(throws: RuntimeFailure.self) { try await client.disconnect(linear) }
    #expect(try client.configuration().apps.isEmpty)
    #expect(try Data(contentsOf: file) == original)
    #expect(try await client.statuses().isEmpty)
  }

  @Test func readsIndividualHandshakeStatesEvenWhenTheCLIExitsNonzero() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "mcp.json")
    let encoded = Data(#"""
      {"mcpServers": {
        "iori-linear": {"url":"https://mcp.linear.app/mcp","description":"Iori connection: Linear"},
        "iori-notion": {"url":"https://mcp.notion.com/mcp","description":"Iori connection: Notion"}
      }}
      """#.utf8)
    try encoded.write(to: config)
    let fixture = root.appending(path: "pi")
    try """
      #!/bin/sh
      [ "$1 $2 $3" = "mcp list --json" ] && [ -f "$PI_CODING_AGENT_DIR/mcp.json" ] || exit 2
      cat <<'JSON'
      {"servers":[{"name":"iori-linear","scope":"global","state":"connected"},{"name":"iori-notion","scope":"global","state":"needs-auth"},{"name":"unowned","scope":"global","state":"connected"}]}
      JSON
      exit 1
      """.write(to: fixture, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
    let client = PiConnections(binary: fixture.path, agentDirectory: root, environment: [:])
    #expect(try client.configuration().allowsStatusCheck)
    #expect(try await client.statuses() == ["iori-linear": .connected, "iori-notion": .needsSignIn])

    let unrelated = Data(#"""
      {"mcpServers": {
        "iori-linear": {"url":"https://mcp.linear.app/mcp","description":"Iori connection: Linear"},
        "other": {"command":"must-not-be-started"}
      }}
      """#.utf8)
    try unrelated.write(to: config)
    #expect(try !client.configuration().allowsStatusCheck)
    #expect(try await client.statuses().isEmpty)
  }

  private func makeDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "loki-connections-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }
}
