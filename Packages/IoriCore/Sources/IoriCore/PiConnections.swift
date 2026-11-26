import Foundation

public struct PiConnector: Identifiable, Equatable, Sendable {
  public enum Category: String, CaseIterable, Sendable {
    case productivity = "Productivity"
    case developerTools = "Developer tools"
    case custom = "Custom"
  }

  public let id: String
  public let name: String
  public let detail: String
  public let endpoint: URL
  public let category: Category
  public let symbol: String

  public static let catalog: [Self] = [
    .catalogApp("linear", "Linear", "Issues, projects and team workflows",
      "https://mcp.linear.app/mcp", .productivity, "checkmark.circle"),
    .catalogApp("notion", "Notion", "Pages, notes and workspace knowledge",
      "https://mcp.notion.com/mcp", .productivity, "doc.text"),
    .catalogApp("sentry", "Sentry", "Errors and application diagnostics",
      "https://mcp.sentry.dev/mcp", .developerTools, "waveform.path.ecg"),
    .catalogApp("cloudflare-docs", "Cloudflare Docs", "Search Cloudflare developer documentation",
      "https://docs.mcp.cloudflare.com/mcp", .developerTools, "cloud"),
  ]

  private static func catalogApp(_ id: String, _ name: String, _ detail: String, _ url: String,
    _ category: Category, _ symbol: String) -> Self
  {
    Self(id: "iori-" + id, name: name, detail: detail, endpoint: URL(string: url)!,
      category: category, symbol: symbol)
  }

  public static func custom(name: String, endpoint: String) throws -> Self {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil,
      let endpoint = validEndpoint(endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
    else { throw RuntimeFailure("Enter a name and a valid HTTPS MCP URL, without credentials.") }
    return custom(id: "iori-custom-" + UUID().uuidString.lowercased(), name: name, endpoint: endpoint)
  }

  fileprivate static func custom(id: String, name: String, endpoint: URL) -> Self {
    Self(id: id, name: name, detail: endpoint.host() ?? "", endpoint: endpoint,
      category: .custom, symbol: "link")
  }

  fileprivate static func validEndpoint(_ input: String) -> URL? {
    guard let parts = URLComponents(string: input),
      let host = parts.host?.lowercased(), !host.isEmpty,
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.scheme == "https" || (parts.scheme == "http" && host == "127.0.0.1")
    else { return nil }
    return parts.url
  }
}

@MainActor public struct PiConnections {
  public enum Status: Equatable, Sendable {
    case configured, connected, needsSignIn, unavailable
  }

  public struct Configuration: Sendable {
    public let apps: [PiConnector]
    /// Pi's list command starts every enabled server. A background refresh
    /// must not start servers a user configured elsewhere.
    public let allowsStatusCheck: Bool
  }

  private let binary: String?
  private let configFile: URL
  private let environment: [String: String]
  private static let marker = "Iori connection: "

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
    let entries = try readEntries()
    let apps = entries.compactMap { Self.managedApp(id: $0.key, raw: $0.value) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    let ours = Set(apps.map(\.id))
    let allowsStatusCheck = entries.allSatisfy { key, raw in
      (raw as? [String: Any])?["enabled"] as? Bool == false || ours.contains(key)
    }
    return Configuration(apps: apps, allowsStatusCheck: allowsStatusCheck)
  }

  public func connect(_ app: PiConnector) async throws {
    let entries = try readEntries()
    let matches = entries.filter { Self.normalized($0.key) == Self.normalized(app.id) }
    if matches.isEmpty {
      try await command(["add", app.id, "--url", app.endpoint.absoluteString,
        "--description", Self.marker + app.name],
        failure: "Pi could not save this connection. Check that it supports MCP.")
    } else {
      try requireManaged(app, in: entries)
    }
    try requireManaged(app, in: readEntries())
    // Pi handles browser launch, PKCE, token storage and the post-auth
    // handshake. Success also covers servers that do not require sign-in.
    try await command(["login", app.id, "--timeout", "180"], timeout: .seconds(250),
      failure: "Pi could not establish this connection. Check the endpoint or complete sign-in and try again.")
  }

  public func disconnect(_ app: PiConnector) async throws {
    try requireManaged(app, in: readEntries())
    try await command(["logout", app.id], failure: "Pi could not clear the stored sign-in.")
    try requireManaged(app, in: readEntries())
    try await command(["remove", app.id], failure: "Pi could not remove this connection.")
    guard try readEntries()[app.id] == nil else { throw RuntimeFailure("The connection was not removed.") }
  }

  public func statuses() async throws -> [String: Status] {
    let snapshot = try configuration()
    guard snapshot.allowsStatusCheck, !snapshot.apps.isEmpty else { return [:] }
    let response = try await run(["list", "--json"], timeout: .seconds(20))
    // Pi returns status 1 if even one server needs authentication. The JSON
    // still reports the state of each result, so decode it even in that case.
    guard let report = try? JSONDecoder().decode(Report.self, from: response.output)
    else { throw RuntimeFailure("Pi did not return connection states. Try reconnecting an individual app.") }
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

  private func readEntries() throws -> [String: Any] {
    do {
      let data = try Data(contentsOf: configFile)
      guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        doc["mcpServers"] == nil || doc["mcpServers"] is [String: Any]
      else { throw RuntimeFailure("Pi’s MCP configuration is not valid.") }
      return doc["mcpServers"] as? [String: Any] ?? [:]
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return [:]
    } catch {
      throw RuntimeFailure("Iori could not read Pi’s MCP configuration.")
    }
  }

  private func requireManaged(_ app: PiConnector, in entries: [String: Any]) throws {
    let matches = entries.filter { Self.normalized($0.key) == Self.normalized(app.id) }
    guard matches.count == 1, let raw = matches[app.id], Self.managedApp(id: app.id, raw: raw) == app
    else { throw RuntimeFailure("A connection with this ID is managed outside Iori. No settings were overwritten.") }
  }

  private static func normalized(_ id: String) -> String {
    id.lowercased().replacingOccurrences(of: "-", with: "_")
  }

  private static func managedApp(id: String, raw: Any) -> PiConnector? {
    guard id.hasPrefix("iori-"), let entry = raw as? [String: Any],
      entry["type"] as? String == "http" || entry["type"] as? String == "streamable-http" || entry["type"] == nil,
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

  private func command(_ arguments: [String], timeout: Duration = .seconds(10), failure: String)
    async throws
  {
    let response = try await run(arguments, timeout: timeout)
    guard response.status == 0 else { throw RuntimeFailure(failure) }
  }

  private func run(_ arguments: [String], timeout: Duration) async throws -> PiMCPCommand.Output {
    guard let binary else { throw RuntimeFailure("Install Pi with MCP support to connect apps.") }
    return try await PiMCPCommand().run(binary: binary, arguments: ["mcp"] + arguments,
      environment: environment, timeout: timeout)
  }
}

@MainActor private final class PiMCPCommand {
  struct Output {
    let status: Int32
    let output: Data
  }

  private let process = OwnedProcess()
  private var completion: CheckedContinuation<Output, Error>?
  private var deadline: Task<Void, Never>?
  private var output = Data()

  func run(binary: String, arguments: [String], environment: [String: String], timeout: Duration)
    async throws -> Output
  {
    try Task.checkCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        completion = continuation
        do {
          try process.start(binary: binary, arguments: arguments, directory: "/", environment: environment,
            receive: { [weak self] data in
              guard let self, completion != nil else { return }
              // Never retain the OAuth URL printed by the login command.
              guard arguments == ["mcp", "list", "--json"] else { return }
              guard output.count + data.count <= 2 * 1024 * 1024 else {
                finish(.failure(RuntimeFailure("Pi’s connection report is too large.")))
                return
              }
              output.append(data)
            }, exited: { [weak self] status in
              guard let self else { return }
              process.didExit()
              finish(.success(Output(status: status, output: output)))
            })
          deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.finish(.failure(RuntimeFailure("Pi did not respond in time. Try again.")))
          }
        } catch {
          finish(.failure(RuntimeFailure("Iori could not start Pi.")))
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
    }
  }

  private func finish(_ result: Result<Output, Error>) {
    guard let completion else { return }
    self.completion = nil
    deadline?.cancel()
    process.stop()
    completion.resume(with: result)
  }
}
