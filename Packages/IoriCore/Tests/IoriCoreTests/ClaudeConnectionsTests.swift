import Foundation
import Testing
@testable import IoriCore

@Suite @MainActor struct ClaudeConnectionsTests {
  @Test func connectsCatalogAppIntoClaudeJson() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: ".claude.json")
    try Data(#"{"theme":"dark"}"#.utf8).write(to: file)
    let client = ClaudeConnections(configFile: file)
    let linear = try #require(PiConnector.catalog.first { $0.name == "Linear" })
    try await client.connect(linear)
    let apps = try client.configuration().apps
    #expect(apps == [linear])
    #expect(try await client.statuses() == [linear.id: .configured])
    let doc = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(doc["theme"] as? String == "dark")
    let servers = try #require(doc["mcpServers"] as? [String: Any])
    let entry = try #require(servers[linear.id] as? [String: Any])
    #expect(entry["url"] as? String == linear.endpoint.absoluteString)
    #expect(entry["type"] as? String == "http")
  }

  @Test func refusesToOverwriteForeignServerWithSameNormalizedId() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: ".claude.json")
    let original = Data(#"""
      {"mcpServers":{"iori_linear":{"type":"http","url":"https://another.example/mcp"}}}
      """#.utf8)
    try original.write(to: file)
    let client = ClaudeConnections(configFile: file)
    let linear = try #require(PiConnector.catalog.first { $0.name == "Linear" })
    await #expect(throws: RuntimeFailure.self) { try await client.connect(linear) }
    #expect(try Data(contentsOf: file) == original)
  }

  @Test func disconnectRemovesOnlyManagedEntry() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: ".claude.json")
    let client = ClaudeConnections(configFile: file)
    let linear = try #require(PiConnector.catalog.first { $0.name == "Linear" })
    try await client.connect(linear)
    try await client.disconnect(linear)
    #expect(try client.configuration().apps.isEmpty)
    let doc = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let servers = try #require(doc["mcpServers"] as? [String: Any])
    #expect(servers.isEmpty)
  }

  @Test func workspaceSoulImportReadsClaudeMarkdown() throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(WorkspaceSoulImport.claudeMarkdown(in: root.path) == nil)
    try "Be terse.\n".write(
      to: root.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
    #expect(WorkspaceSoulImport.claudeMarkdown(in: root.path) == "Be terse.")
  }

  @Test func permissionModeArgumentsToggleHostPromptTool() {
    let yolo = StreamProtocol.arguments(runtime: .claude, sessionID: nil, prompt: "x")
    #expect(yolo.contains("bypassPermissions"))
    #expect(!yolo.contains("--permission-prompt-tool"))
    let interactive = StreamProtocol.arguments(
      runtime: .claude, sessionID: nil, prompt: "x",
      permissionMode: BotPermissionMode.default.rawValue)
    #expect(interactive.contains("default"))
    #expect(interactive.contains("--permission-prompt-tool"))
    #expect(interactive.contains("stdio"))
  }

  private func makeDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "iori-claude-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }
}
