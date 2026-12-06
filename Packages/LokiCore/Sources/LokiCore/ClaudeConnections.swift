import Foundation

/// User-scoped MCP servers in .claude.json.
@MainActor public struct ClaudeConnections {
  public typealias Status = PiConnections.Status
  public typealias Configuration = PiConnections.Configuration
  private let configFile: URL
  public init() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
    let root = override.flatMap { $0.isEmpty ? nil : URL(filePath: ($0 as NSString).expandingTildeInPath) } ?? home
    self.init(configFile: root.appending(path: ".claude.json"))
  }
  init(configFile: URL) {
    self.configFile = configFile
  }
  public func configuration() throws -> Configuration {
    Configuration(apps: try readConfiguration().apps, allowsStatusCheck: false)
  }
  public func connect(_ app: PiConnector) async throws {
    var config = try readConfiguration()
    if let existing = config.matches(for: app).first {
      guard config.managedApp(id: existing.key, raw: existing.value) == app else { throw MCPConfiguration.unmanaged }
      return
    }
    config.entries[app.id] = [
      "type": "http", "url": app.endpoint.absoluteString, "description": MCPConfiguration.marker + app.name,
    ]
    try config.write()
  }
  public func disconnect(_ app: PiConnector) async throws {
    var config = try readConfiguration()
    try config.requireManaged(app)
    config.entries.removeValue(forKey: app.id)
    try config.write()
    try readConfiguration().requireRemoved(app)
  }
  public func statuses() async throws -> [String: Status] {
    // Saving a Claude entry does not perform a handshake.
    Dictionary(uniqueKeysWithValues: try configuration().apps.map { ($0.id, .configured) })
  }
  private func readConfiguration() throws -> MCPConfiguration { try MCPConfiguration(file: configFile, claude: true) }
}
