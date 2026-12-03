import Foundation

/// User-scoped Claude Code MCP servers under `~/.claude.json` → `mcpServers`.
/// Catalog/custom apps use the same `iori-` ids as Pi so the sheet stays shared.
@MainActor public struct ClaudeConnections {
  public typealias Status = PiConnections.Status
  public typealias Configuration = PiConnections.Configuration

  private let configFile: URL
  private static let marker = "Iori connection: "

  public init() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
    let root = (override?.isEmpty == false)
      ? URL(filePath: (override! as NSString).expandingTildeInPath)
      : home
    // CLAUDE_CONFIG_DIR replaces ~/.claude; .claude.json still sits beside it
    // at the home root unless the env points at a custom home-like directory.
    let file = override?.isEmpty == false
      ? root.appending(path: ".claude.json")
      : home.appending(path: ".claude.json")
    self.init(configFile: file)
  }

  init(configFile: URL) {
    self.configFile = configFile
  }

  public func configuration() throws -> Configuration {
    let entries = try readEntries()
    let apps = entries.compactMap { Self.managedApp(id: $0.key, raw: $0.value) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return Configuration(apps: apps, allowsStatusCheck: false)
  }

  public func connect(_ app: PiConnector) async throws {
    var entries = try readEntries()
    let matches = entries.filter { Self.normalized($0.key) == Self.normalized(app.id) }
    if let existing = matches.first, Self.managedApp(id: existing.key, raw: existing.value) != app {
      throw RuntimeFailure("此 ID 的连接由 Iori 之外管理，未改写任何设置。")
    }
    if matches.isEmpty {
      entries[app.id] = [
        "type": "http",
        "url": app.endpoint.absoluteString,
        "description": Self.marker + app.name,
      ]
      try writeEntries(entries)
    }
  }

  public func disconnect(_ app: PiConnector) async throws {
    var entries = try readEntries()
    try requireManaged(app, in: entries)
    entries.removeValue(forKey: app.id)
    try writeEntries(entries)
    guard try readEntries()[app.id] == nil else { throw RuntimeFailure("连接未能移除。") }
  }

  public func statuses() async throws -> [String: Status] {
    let apps = try configuration().apps
    // Claude only persists MCP entries. There is no live handshake here — never
    // claim Connected until a runtime can verify the server answered.
    return Dictionary(uniqueKeysWithValues: apps.map { ($0.id, Status.configured) })
  }

  private func readEntries() throws -> [String: Any] {
    do {
      let data = try Data(contentsOf: configFile)
      guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        doc["mcpServers"] == nil || doc["mcpServers"] is [String: Any]
      else { throw RuntimeFailure("Claude 的 MCP 配置无效。") }
      return doc["mcpServers"] as? [String: Any] ?? [:]
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return [:]
    } catch let error as RuntimeFailure {
      throw error
    } catch {
      throw RuntimeFailure("Iori 无法读取 Claude 的 MCP 配置。")
    }
  }

  private func writeEntries(_ entries: [String: Any]) throws {
    var doc: [String: Any] = [:]
    if let data = try? Data(contentsOf: configFile),
      let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      doc = existing
    }
    doc["mcpServers"] = entries
    let payload = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
    try FileManager.default.createDirectory(
      at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try payload.write(to: configFile, options: .atomic)
  }

  private func requireManaged(_ app: PiConnector, in entries: [String: Any]) throws {
    let matches = entries.filter { Self.normalized($0.key) == Self.normalized(app.id) }
    guard matches.count == 1, let raw = matches[app.id], Self.managedApp(id: app.id, raw: raw) == app
    else { throw RuntimeFailure("此 ID 的连接由 Iori 之外管理，未改写任何设置。") }
  }

  private static func normalized(_ id: String) -> String {
    id.lowercased().replacingOccurrences(of: "-", with: "_")
  }

  private static func managedApp(id: String, raw: Any) -> PiConnector? {
    guard id.hasPrefix("iori-"), let entry = raw as? [String: Any],
      entry["type"] as? String == "http" || entry["type"] as? String == "sse"
        || entry["type"] as? String == "streamable-http" || entry["type"] == nil,
      entry["command"] == nil, entry["headers"] == nil, entry["auth"] == nil, entry["oauth"] == nil,
      let url = entry["url"] as? String, let endpoint = PiConnector.validEndpoint(url),
      let description = entry["description"] as? String, description.hasPrefix(marker)
    else { return nil }
    let name = String(description.dropFirst(marker.count))
    if let match = PiConnector.catalog.first(where: { $0.id == id }) {
      return endpoint == match.endpoint && name == match.name ? match : nil
    }
    let prefix = "iori-custom-"
    guard id.hasPrefix(prefix), UUID(uuidString: String(id.dropFirst(prefix.count))) != nil,
      !name.isEmpty, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil
    else { return nil }
    return PiConnector.custom(id: id, name: name, endpoint: endpoint)
  }
}

public enum WorkspaceSoulImport {
  /// Reads `CLAUDE.md` (or `.claude/CLAUDE.md`) from a working directory.
  public static func claudeMarkdown(in directory: String) -> String? {
    let root = URL(filePath: directory)
    let candidates = [
      root.appending(path: "CLAUDE.md"),
      root.appending(path: ".claude").appending(path: "CLAUDE.md"),
    ]
    for file in candidates {
      guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
    }
    return nil
  }
}
