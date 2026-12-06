import Foundation

public struct PiConnector: Identifiable, Equatable, Sendable {
  public enum Category: String, CaseIterable, Sendable {
    case productivity = "效率办公"
    case developerTools = "开发工具"
    case custom = "自定义"
  }
  public let id: String
  public let name: String
  public let detail: String
  public let endpoint: URL
  public let category: Category
  public let symbol: String
  public static let catalog: [Self] = [
    .catalogApp("linear", "Linear", "任务、项目与团队工作流",
      "https://mcp.linear.app/mcp", .productivity, "checkmark.circle"),
    .catalogApp("notion", "Notion", "页面、笔记与工作区知识库",
      "https://mcp.notion.com/mcp", .productivity, "doc.text"),
    .catalogApp("sentry", "Sentry", "错误追踪与应用诊断",
      "https://mcp.sentry.dev/mcp", .developerTools, "waveform.path.ecg"),
    .catalogApp("cloudflare-docs", "Cloudflare Docs", "搜索 Cloudflare 开发者文档",
      "https://docs.mcp.cloudflare.com/mcp", .developerTools, "cloud"),
  ]
  private static func catalogApp(_ id: String, _ name: String, _ detail: String, _ url: String,
    _ category: Category, _ symbol: String) -> Self {
    // Connection IDs are persisted by Pi and Claude, including in sign-in state.
    Self(id: "iori-" + id, name: name, detail: detail, endpoint: URL(string: url)!,
      category: category, symbol: symbol)
  }
  public static func custom(name: String, endpoint: String) throws -> Self {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil,
      let endpoint = validEndpoint(endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
    else { throw RuntimeFailure("请输入名称和有效的 HTTPS MCP URL（不含账号密码）。") }
    return custom(id: "iori-custom-" + UUID().uuidString.lowercased(), name: name, endpoint: endpoint)
  }
  static func custom(id: String, name: String, endpoint: URL) -> Self {
    Self(id: id, name: name, detail: endpoint.host() ?? "", endpoint: endpoint,
      category: .custom, symbol: "link")
  }
  static func validEndpoint(_ input: String) -> URL? {
    guard let parts = URLComponents(string: input),
      let host = parts.host?.lowercased(), !host.isEmpty,
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.scheme == "https" || (parts.scheme == "http" && host == "127.0.0.1") else { return nil }
    return parts.url
  }
}

@MainActor public struct PiConnections {
  public enum Status: Equatable, Sendable {
    case configured, connected, needsSignIn, unavailable
  }
  public struct Configuration: Sendable {
    public let apps: [PiConnector]
    /// Pi list starts enabled servers, so skip background checks if any are unmanaged.
    public let allowsStatusCheck: Bool
    public init(apps: [PiConnector], allowsStatusCheck: Bool) {
      self.apps = apps
      self.allowsStatusCheck = allowsStatusCheck
    }
  }
  private let binary: String?
  private let configFile: URL
  private let environment: [String: String]
  public init() {
    let environment = ProcessInfo.processInfo.environment
    let binary = RuntimeDiscovery.find(.pi)
    let agentDirectory = environment["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
      ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".pi/agent").path
    self.init(binary: binary, agentDirectory: URL(filePath: (agentDirectory as NSString).expandingTildeInPath),
      environment: environment)
  }
  init(binary: String?, agentDirectory: URL, environment: [String: String]) {
    self.binary = binary
    configFile = agentDirectory.appending(path: "mcp.json")
    var environment = environment
    environment["PI_CODING_AGENT_DIR"] = agentDirectory.path
    if let binary {
      let path = environment["PATH"] ?? "/usr/bin:/bin"
      environment["PATH"] = URL(filePath: binary).deletingLastPathComponent().path
        + ":/opt/homebrew/bin:/usr/local/bin:" + path
    }
    self.environment = environment
  }
  public func configuration() throws -> Configuration {
    let config = try readConfiguration()
    let apps = config.apps
    let ours = Set(apps.map(\.id))
    let allowsStatusCheck = config.entries.allSatisfy { key, raw in
      (raw as? [String: Any])?["enabled"] as? Bool == false || ours.contains(key)
    }
    return Configuration(apps: apps, allowsStatusCheck: allowsStatusCheck)
  }
  public func connect(_ app: PiConnector) async throws {
    let config = try readConfiguration()
    if config.matches(for: app).isEmpty {
      try await command(["add", app.id, "--url", app.endpoint.absoluteString,
        "--description", MCPConfiguration.marker + app.name], failure: "Pi 无法保存此连接。请确认它支持 MCP。")
    } else { try config.requireManaged(app) }
    try readConfiguration().requireManaged(app)
    try await command(["login", app.id, "--timeout", "180"], timeout: .seconds(250),
      failure: "Pi 无法建立此连接。请检查地址，或完成登录后重试。")
  }
  public func disconnect(_ app: PiConnector) async throws {
    try readConfiguration().requireManaged(app)
    try await command(["logout", app.id], failure: "Pi 无法清除已保存的登录凭据。")
    try readConfiguration().requireManaged(app)
    try await command(["remove", app.id], failure: "Pi 无法移除此连接。")
    try readConfiguration().requireRemoved(app)
  }
  public func statuses() async throws -> [String: Status] {
    let snapshot = try configuration()
    guard snapshot.allowsStatusCheck, !snapshot.apps.isEmpty else { return [:] }
    let response = try await run(["list", "--json"], timeout: .seconds(20))
    // Pi can report valid per-server states with exit status 1 when sign-in is needed.
    guard let report = try? JSONDecoder().decode(Report.self, from: response.output)
    else { throw RuntimeFailure("Pi 未返回连接状态。请尝试重新连接单个应用。") }
    let current = try configuration()
    let ids = Set(snapshot.apps.filter { current.apps.contains($0) }.map(\.id))
    return report.servers.reduce(into: [:]) { result, server in
      guard ids.contains(server.name), server.scope == "global" else { return }
      switch server.state {
      case "connected": result[server.name] = .connected
      case "needs-auth": result[server.name] = .needsSignIn
      default: result[server.name] = .unavailable
      }
    }
  }

  private struct Report: Decodable {
    struct Server: Decodable { let name: String; let scope: String; let state: String }
    let servers: [Server]
  }
  private func readConfiguration() throws -> MCPConfiguration { try MCPConfiguration(file: configFile) }
  private func command(_ arguments: [String], timeout: Duration = .seconds(10), failure: String)
    async throws {
    let response = try await run(arguments, timeout: timeout)
    guard response.status == 0 else { throw RuntimeFailure(failure) }
  }
  private func run(_ arguments: [String], timeout: Duration) async throws -> OwnedProcess.CapturedOutput {
    guard let binary else { throw RuntimeFailure("请先安装支持 MCP 的 Pi 以连接应用。") }
    do {
      return try await OwnedProcess.capture(binary: binary, arguments: ["mcp"] + arguments, workdir: "/",
        timeout: timeout, limit: arguments == ["list", "--json"] ? 2 * 1024 * 1024 : nil,
        environment: environment)
    } catch OwnedProcess.CaptureFailure.timeout {
      throw RuntimeFailure("Pi 未及时响应，请重试。")
    } catch OwnedProcess.CaptureFailure.outputLimit {
      throw RuntimeFailure("Pi 的连接报告过大。")
    } catch OwnedProcess.CaptureFailure.launch {
      throw RuntimeFailure("Loki 无法启动 Pi。")
    }
  }
}

struct MCPConfiguration {
  // Preserve the ownership marker in existing MCP configurations.
  static let marker = "Iori connection: "
  static let unmanaged = RuntimeFailure("此 ID 的连接由 Loki 之外管理，未改写任何设置。")
  private let file: URL
  private let transports: Set<String>
  private var document: [String: Any]
  var entries: [String: Any] {
    get { document["mcpServers"] as? [String: Any] ?? [:] }
    set { document["mcpServers"] = newValue }
  }
  init(file: URL, claude: Bool = false) throws {
    self.file = file
    transports = claude ? ["http", "streamable-http", "sse"] : ["http", "streamable-http"]
    let runtime = claude ? "Claude" : "Pi"
    do {
      guard let doc = try Self.readDocument(file),
        doc["mcpServers"] == nil || doc["mcpServers"] is [String: Any]
      else { throw RuntimeFailure("\(runtime) 的 MCP 配置无效。") }
      document = doc
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      document = [:]
    } catch let error as RuntimeFailure where claude {
      throw error
    } catch { throw RuntimeFailure("Loki 无法读取 \(runtime) 的 MCP 配置。") }
  }

  var apps: [PiConnector] {
    entries.compactMap { managedApp(id: $0.key, raw: $0.value) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
  func matches(for app: PiConnector) -> [String: Any] {
    let id = Self.normalized(app.id)
    return entries.filter { Self.normalized($0.key) == id }
  }
  func requireRemoved(_ app: PiConnector) throws {
    guard entries[app.id] == nil else { throw RuntimeFailure("连接未能移除。") }
  }
  private static func readDocument(_ file: URL) throws -> [String: Any]? {
    try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
  }
  func write() throws {
    // Preserve unrelated settings even if Claude updated the document after the initial read.
    var latest = (try? Self.readDocument(file)) ?? [:]
    latest["mcpServers"] = entries
    let payload = try JSONSerialization.data(withJSONObject: latest, options: [.prettyPrinted, .sortedKeys])
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try payload.write(to: file, options: .atomic)
  }
  func requireManaged(_ app: PiConnector) throws {
    let matches = matches(for: app)
    guard matches.count == 1, let raw = matches[app.id], managedApp(id: app.id, raw: raw) == app
    else { throw Self.unmanaged }
  }
  private static func normalized(_ id: String) -> String {
    id.lowercased().replacingOccurrences(of: "-", with: "_")
  }
  func managedApp(id: String, raw: Any) -> PiConnector? {
    guard id.hasPrefix("iori-"), let entry = raw as? [String: Any],
      entry["type"] == nil || transports.contains(entry["type"] as? String ?? ""),
      entry["command"] == nil, entry["headers"] == nil, entry["auth"] == nil, entry["oauth"] == nil,
      let url = entry["url"] as? String, let endpoint = PiConnector.validEndpoint(url),
      let description = entry["description"] as? String, description.hasPrefix(Self.marker) else { return nil }
    let name = String(description.dropFirst(Self.marker.count))
    if let match = PiConnector.catalog.first(where: { $0.id == id }) {
      return endpoint == match.endpoint && name == match.name ? match : nil
    }
    let prefix = "iori-custom-"
    guard id.hasPrefix(prefix), UUID(uuidString: String(id.dropFirst(prefix.count))) != nil,
      !name.isEmpty, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
    return PiConnector.custom(id: id, name: name, endpoint: endpoint)
  }
}
