import Foundation
import Observation

public struct RuntimeModel: Equatable, Sendable, Identifiable {
  public let id: String
  public let name: String
  public let efforts: [String]
}
public enum RuntimeCapabilities {
  public static func supportsPersonalAgent(_ runtime: RuntimeKind) -> Bool {
    runtime == .claude || runtime == .pi
  }

  /// Whether this runtime has been exercised end to end. A room queues several
  /// real turns, so it only accepts members whose adapter is known to work.
  public static func isVerified(_ runtime: RuntimeKind) -> Bool {
    switch runtime {
    case .codex, .claude, .pi: true
    case .agy: false
    }
  }

  /// Whether one process can carry every turn of a conversation.
  ///
  /// Claude reads a `user` message from stdin between turns; Pi reads RPC
  /// commands. Codex and agy are one process per turn, so a resident connection
  /// for them would only leak a process.
  public static func keepsProcessAlive(_ runtime: RuntimeKind) -> Bool {
    switch runtime {
    case .claude, .pi: true
    case .codex, .agy: false
    }
  }

  /// Whether a turn can carry a picture.
  ///
  /// Codex takes local files through app-server. Pi and Claude take inline bytes.
  /// A runtime that cannot take a picture must refuse rather than drop it.
  public static func acceptsImages(_ runtime: RuntimeKind) -> Bool {
    switch runtime {
    case .codex, .claude, .pi: true
    case .agy: false
    }
  }
  public static func verification(_ runtime: RuntimeKind) -> String {
    switch runtime {
    case .codex: "Codex · text/resume and group chat historically verified"
    case .claude: "Claude · text/resume and tool calls verified; tools run without an approval prompt"
    case .pi: "Pi/omp · RPC mode verified: resident turns, steering, images, thinking levels"
    case .agy: "agy · adapter unverified; print permission contract unresolved"
    }
  }
  public static func controlReason(_ runtime: RuntimeKind, available: Bool) -> String {
    guard available else { return "Model/thinking controls unavailable until a local CLI is found. Refresh availability." }
    switch runtime {
    case .codex: return "Refresh reads this CLI's public model catalog. Catalog choices are advertised, not live model/effort verified."
    case .claude: return "Refresh reads installed public --help. Only advertised aliases/efforts are offered; model/effort combinations require live verification."
    case .agy: return "CLI help supports --model/--effort; adapter controls stay unavailable until permission interoperability is verified."
    case .pi: return "Model and thinking level are passed to the CLI; `pi --list-models` reports which models carry thinking and images."
    }
  }
  public static func models(_ result: [String: Any]) -> [RuntimeModel] {
    var seen = Set<String>()
    return (result["data"] as? [[String: Any]] ?? []).compactMap { row in
      guard row["hidden"] as? Bool != true, let id = row["model"] as? String,
        !id.isEmpty, seen.insert(id).inserted else { return nil }
      let efforts = (row["supportedReasoningEfforts"] as? [[String: Any]] ?? [])
        .compactMap { $0["reasoningEffort"] as? String }
      return RuntimeModel(id: id, name: row["displayName"] as? String ?? id,
        efforts: Array(NSOrderedSet(array: efforts)) as? [String] ?? [])
    }
  }
  public static func loginSummary(_ result: [String: Any]) -> String {
    if result["account"] as? [String: Any] != nil { return "CLI reports signed in; chat readiness is not guaranteed." }
    if result["requiresOpenaiAuth"] as? Bool == true { return "Login required. Run codex login in Terminal." }
    if result["requiresOpenaiAuth"] as? Bool == false { return "CLI reports no login required for its configured runtime." }
    return "Login status unavailable; login remains CLI-owned."
  }
}

/// Metadata only: never starts/resumes a thread or turn, never answers a server permission request.
@MainActor public final class CodexCatalogProbe {
  private let process = OwnedProcess()
  private var buffer = Data()
  private var completed = false
  private var deadline: Task<Void, Never>?
  private var pages = 0
  private var cursors = Set<String>()
  private var models: [RuntimeModel] = []
  private var login = "Login status not checked"
  private var completion: (Result<([RuntimeModel], String), Error>) -> Void = { _ in }
  public init() {}
  public func start(binary: String, directory: String,
    completion: @escaping (Result<([RuntimeModel], String), Error>) -> Void) throws {
    self.completion = completion
    try process.start(binary: binary, arguments: ["app-server", "--listen", "stdio://"],
      directory: directory, receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] _ in self?.finish(.failure(RuntimeFailure("Catalog connection closed before completion."))) })
    try send(["id": 1, "method": "initialize", "params": [
      "clientInfo": ["name": "grollia", "version": "0.2.0"], "capabilities": ["experimentalApi": false]]])
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      guard !Task.isCancelled else { return }
      self?.finish(.failure(RuntimeFailure("Catalog request timed out. Check CLI availability/login in Terminal.")))
    }
  }
  public func cancel() { finish(.failure(RuntimeFailure("Catalog request cancelled."))) }
  private func send(_ value: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: value)
    data.append(10)
    try process.write(data)
  }
  private func receive(_ bytes: Data) {
    guard !completed else { return }
    buffer.append(bytes)
    guard buffer.count < 4 * 1024 * 1024 else {
      finish(.failure(RuntimeFailure("Catalog frame too large."))); return
    }
    while let end = buffer.firstIndex(of: 10), !completed {
      let line = Data(buffer.prefix(upTo: end)); buffer.removeSubrange(...end)
      do {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
        if object["method"] != nil {
          if object["id"] != nil {
            finish(.failure(RuntimeFailure("Catalog requested interactive permission. No approval was sent.")))
          }
          continue
        }
        if object["error"] != nil {
          // Do not log provider diagnostics/account payloads.
          finish(.failure(RuntimeFailure("CLI rejected metadata discovery. Model controls remain unavailable.")))
          continue
        }
        let result = object["result"] as? [String: Any] ?? [:]
        switch object["id"] as? Int {
        case 1:
          try send(["method": "initialized"])
          try send(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
        case 2:
          login = RuntimeCapabilities.loginSummary(result)
          try send(["id": 3, "method": "model/list", "params": ["includeHidden": false, "limit": 100]])
        case 3:
          pages += 1
          for model in RuntimeCapabilities.models(result) where !models.contains(where: { $0.id == model.id }) {
            models.append(model)
          }
          if let cursor = result["nextCursor"] as? String, !cursor.isEmpty {
            guard pages < 5, cursors.insert(cursor).inserted else {
              finish(.failure(RuntimeFailure("Catalog pagination exceeded its limit."))); return
            }
            try send(["id": 3, "method": "model/list", "params": ["includeHidden": false, "limit": 100, "cursor": cursor]])
          } else { finish(.success((models, login))) }
        default: break
        }
      } catch { finish(.failure(RuntimeFailure("Invalid CLI catalog response."))) }
    }
  }
  private func finish(_ result: Result<([RuntimeModel], String), Error>) {
    guard !completed else { return }
    completed = true
    deadline?.cancel()
    process.stop()
    let callback = completion
    completion = { _ in }
    callback(result)
  }
}

/// Reads `pi --list-models`, the CLI's own advertisement of what it can run.
///
/// The output is a fixed-width table, so the columns are read by position
/// rather than by splitting on whitespace: a model id can contain spaces in its
/// display column, and the thinking/image columns are what the settings sheet
/// needs to know before offering a choice.
@MainActor public final class PiCatalogProbe {
  private let process = OwnedProcess()
  private var output = Data()
  private var terminal = false
  private var timeout: Task<Void, Never>?
  private var completion: (Result<[RuntimeModel], Error>) -> Void = { _ in }
  public init() {}

  public func start(
    binary: String, directory: String,
    completion: @escaping (Result<[RuntimeModel], Error>) -> Void
  ) throws {
    self.completion = completion
    try process.start(
      binary: binary, arguments: ["--list-models"], directory: directory,
      receive: { [weak self] data in
        guard let self, !self.terminal else { return }
        self.output.append(data)
        if self.output.count > 4 * 1024 * 1024 {
          self.finish(.failure(RuntimeFailure("Pi model catalog exceeded its size limit.")))
        }
      },
      exited: { [weak self] code in
        guard let self, !self.terminal else { return }
        guard code == 0, let text = String(data: self.output, encoding: .utf8) else {
          self.finish(.failure(RuntimeFailure("Could not read the Pi model catalog.")))
          return
        }
        self.finish(.success(Self.parse(text)))
      })
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      guard !Task.isCancelled else { return }
      self?.finish(.failure(RuntimeFailure("Pi model catalog timed out.")))
    }
  }

  public func cancel() { finish(.failure(RuntimeFailure("Pi model catalog cancelled."))) }

  /// Column positions come from the header, so a CLI that widens a column still
  /// parses. The model id is everything between the provider and the context
  /// columns, which keeps an id containing spaces intact.
  static func parse(_ text: String) -> [RuntimeModel] {
    let lines = text.components(separatedBy: "\n")
    guard let header = lines.first else { return [] }
    func column(_ name: String) -> Int? {
      guard let range = header.range(of: name) else { return nil }
      return header.distance(from: header.startIndex, to: range.lowerBound)
    }
    guard let providerColumn = column("provider"), let modelColumn = column("model"),
      let contextColumn = column("context"),
      let thinkingColumn = column("thinking")
    else { return [] }
    let rows: [(provider: String, id: String, thinking: Bool)] = lines.dropFirst().compactMap { line in
      let characters = Array(line)
      guard characters.count > thinkingColumn else { return nil }
      func slice(_ start: Int, _ end: Int) -> String {
        let upper = min(end, characters.count)
        guard start < upper else { return "" }
        return String(characters[start..<upper]).trimmingCharacters(in: .whitespaces)
      }
      let provider = slice(providerColumn, modelColumn)
      let id = slice(modelColumn, contextColumn)
      guard !provider.isEmpty, !id.isEmpty else { return nil }
      return (provider, id, slice(thinkingColumn, characters.count).lowercased().hasPrefix("yes"))
    }
    let providers = Dictionary(grouping: rows, by: \.id).mapValues { Set($0.map(\.provider)) }
    var seen = Set<String>()
    return rows.compactMap { row in
      // Unqualified IDs stay compatible with saved choices. When two providers
      // offer the same model, pass the explicit provider to the CLI.
      let ambiguous = (providers[row.id]?.count ?? 0) > 1
      let id = ambiguous ? row.provider + "/" + row.id : row.id
      guard seen.insert(id).inserted else { return nil }
      return RuntimeModel(id: id, name: ambiguous ? row.id + " · " + row.provider : row.id,
        efforts: row.thinking ? ["low", "medium", "high", "xhigh", "max"] : [])
    }
  }

  private func finish(_ result: Result<[RuntimeModel], Error>) {
    guard !terminal else { return }
    terminal = true
    timeout?.cancel()
    process.stop()
    output = Data()
    let callback = completion
    completion = { _ in }
    callback(result)
  }
}

@MainActor @Observable public final class RuntimeInspector {
  public private(set) var binary: String?
  public private(set) var models: [RuntimeModel] = []
  public private(set) var claude: ClaudeCapabilities?
  public private(set) var status = "Not checked. Refresh to discover the local CLI."
  public private(set) var checking = false
  private var probe: CodexCatalogProbe?
  private var helpProbe: ClaudeHelpProbe?
  private var piProbe: PiCatalogProbe?
  public init() {}
  public var modelChoices: [RuntimeModel] {
    if let claude {
      return claude.models.map { RuntimeModel(id: $0, name: $0.capitalized, efforts: claude.efforts) }
    }
    return models
  }

  public func refresh(runtime: RuntimeKind, override: String, directory: String) {
    cancel()
    binary = RuntimeDiscovery.find(runtime, override: override)
    models = []
    claude = nil
    guard let binary else { status = "CLI not found. Set an absolute executable path in Thread settings or install/login using the CLI itself."; return }
    if runtime == .claude {
      checking = true
      status = "Reading public Claude help; login is CLI-owned and not checked."
      let current = ClaudeHelpProbe()
      helpProbe = current
      do {
        try current.start(binary: binary, directory: directory) { [weak self] result in
          guard let self, self.helpProbe === current else { return }
          self.helpProbe = nil; self.checking = false
          switch result {
          case .success(let capabilities): self.claude = capabilities; self.status = "Public help read. Login not checked; advertised choices are not a model entitlement guarantee."
          case .failure: self.status = "Claude help unavailable. Only Runtime default is supported."
          }
        }
      } catch { current.cancel(); status = "Could not launch public Claude help." }
      return
    }
    if runtime == .pi {
      checking = true
      status = "Reading the CLI's own model catalog…"
      let current = PiCatalogProbe()
      piProbe = current
      do {
        try current.start(binary: binary, directory: directory) { [weak self] result in
          guard let self, self.piProbe === current else { return }
          self.piProbe = nil
          self.checking = false
          switch result {
          case .success(let catalog):
            self.models = catalog
            self.status = catalog.isEmpty
              ? "No models advertised. Only Runtime default is supported."
              : "\(catalog.count) models advertised by the CLI. Login is CLI-owned and not checked."
          case .failure:
            self.status = "Model catalog unavailable. Only Runtime default is supported."
          }
        }
      } catch {
        checking = false
        status = "Could not launch the Pi model catalog."
      }
      return
    }
    guard runtime == .codex else {
      status = "Executable found. Login not checked; manage login in the CLI."
      return
    }
    checking = true
    status = "Reading CLI-owned login status and public model catalog…"
    let current = CodexCatalogProbe()
    probe = current
    do {
      try current.start(binary: binary, directory: directory) { [weak self] result in
        guard let self, self.probe === current else { return }
        self.checking = false
        self.probe = nil
        switch result {
        case .success(let (models, login)): self.models = models; self.status = login
        case .failure(let error): self.status = error.localizedDescription
        }
      }
    } catch { current.cancel(); status = "Could not start CLI metadata discovery. Check the executable/workdir." }
  }
  public func cancel() {
    if checking { status = "Catalog check cancelled." }
    let help = helpProbe
    helpProbe = nil
    help?.cancel()
    let previous = probe
    probe = nil
    previous?.cancel()
    let pi = piProbe
    piProbe = nil
    pi?.cancel()
    checking = false
  }
  public func reset() { cancel(); binary = nil; models = []; claude = nil; status = "Settings changed. Refresh to discover capabilities." }
}
