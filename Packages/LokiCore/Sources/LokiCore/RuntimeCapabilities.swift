import Foundation
import Observation

public struct RuntimeModel: Codable, Equatable, Sendable, Identifiable {
  public let id: String
  public let name: String
  public let efforts: [String]
  var isDefault = false
  var piSelection: PiSelection?
}

extension RuntimeModel {
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(String.self, forKey: .id)
    name = try values.decode(String.self, forKey: .name)
    efforts = try values.decode([String].self, forKey: .efforts)
    isDefault = try values.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    piSelection = try values.decodeIfPresent(PiSelection.self, forKey: .piSelection)
  }
}

struct PiSelection: Codable, Equatable, Sendable {
  let defaultProvider: String
  let defaultModel: String

  static func read(binary: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
    guard URL(filePath: binary).lastPathComponent == "pi" else { return nil }
    let directory = environment["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.pi/agent"
    let file = URL(filePath: (directory as NSString).expandingTildeInPath).appending(path: "settings.json")
    guard let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(Self.self, from: data)
  }
}
/// Parsed CLI version. Missing or unreadable versions never qualify a Router.
public struct CLIVersion: Equatable, Sendable, Comparable {
  public let major: Int
  public let minor: Int
  public let patch: Int
  public let raw: String
  public init(major: Int, minor: Int, patch: Int, raw: String) {
    self.major = major
    self.minor = minor
    self.patch = patch
    self.raw = raw
  }
  public static func parse(_ text: String) -> CLIVersion? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let pattern = #/(?:^|[^0-9])v?(?<major>\d+)\.(?<minor>\d+)(?:\.(?<patch>\d+))?/#
    guard let match = trimmed.firstMatch(of: pattern),
      let major = Int(match.major), let minor = Int(match.minor) else { return nil }
    let patch = match.patch.flatMap { Int($0) } ?? 0
    return CLIVersion(major: major, minor: minor, patch: patch, raw: trimmed)
  }
  public static func < (lhs: CLIVersion, rhs: CLIVersion) -> Bool {
    (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
  }
}

/// Evidence collected from a local CLI without starting a chat turn.
public struct RouterEvidence: Equatable, Sendable {
  public var runtime: RuntimeKind
  public var versionText: String
  public var helpText: String
  /// True only after a protocol check observed zero execution tools.
  public var protocolZeroTools: Bool
  /// A1 counterexample: a read-only sandbox that can still run `pwd`.
  public var readOnlySandboxExecutedCommand: Bool
  public init(runtime: RuntimeKind, versionText: String, helpText: String,
    protocolZeroTools: Bool, readOnlySandboxExecutedCommand: Bool = false) {
    self.runtime = runtime
    self.versionText = versionText
    self.helpText = helpText
    self.protocolZeroTools = protocolZeroTools
    self.readOnlySandboxExecutedCommand = readOnlySandboxExecutedCommand
  }
}

public struct RouterQualification: Equatable, Sendable {
  public var eligible: Bool
  public var runtime: RuntimeKind
  public var version: CLIVersion?
  public var reason: String
  public init(eligible: Bool, runtime: RuntimeKind, version: CLIVersion?, reason: String) {
    self.eligible = eligible
    self.runtime = runtime
    self.version = version
    self.reason = reason
  }
}

public enum RuntimeCapabilities {
  public static let localModel = RuntimeModel(id: "qwen3-4b-4bit", name: "Qwen3 4B",
    efforts: [], isDefault: true)
  public static func usesColleagueMotherboard(_ runtime: RuntimeKind) -> Bool {
    switch runtime {
    case .pi, .opencode, .agy, .codex, .claude: true
    case .local: false
    }
  }

  /// Compatibility with legacy session keys, never sufficient to authorize actions.
  public static func supportsPersonalAgent(_ runtime: RuntimeKind) -> Bool { runtime == .claude || runtime == .pi }
  public static func isVerified(_ runtime: RuntimeKind) -> Bool { true }
  /// Worker execution is independent of routing and process residency.
  public static func supportsWorker(_ runtime: RuntimeKind) -> Bool { runtime != .local && isVerified(runtime) }
  /// Only these CLIs advertise a hard tool-disable switch. Eligibility still
  /// requires version, help and a protocol zero-tool check.
  public static func canDisableExecutionTools(_ runtime: RuntimeKind) -> Bool {
    runtime == .claude || runtime == .pi
  }
  // Claude and Pi accept another turn on their existing stdin.
  public static func keepsProcessAlive(_ runtime: RuntimeKind) -> Bool { runtime == .claude || runtime == .pi }
  public static func acceptsImages(_ runtime: RuntimeKind) -> Bool { runtime != .local }
  public static let noQualifiedRouterNotice =
    "当前运行时不能作为无工具路由。自然语言分派不可用，请使用显式后台命令接单、查询或取消。"
  public static let routerProtocolVersion = 2

  /// Flags that disable execution tools. Workers must not receive these.
  public static func zeroToolArguments(_ runtime: RuntimeKind) -> [String] {
    switch runtime {
    case .claude:
      [
        "--tools", "", "--safe-mode", "--strict-mcp-config", "--mcp-config",
        "{\"mcpServers\":{}}", "--disable-slash-commands", "--no-chrome",
      ]
    case .pi:
      ["--no-tools", "--no-extensions", "--no-mcp", "--no-skills", "--no-context-files"]
    case .codex, .opencode, .agy, .local:
      []
    }
  }

  public static func helpAdvertisesToolDisable(_ runtime: RuntimeKind, help: String) -> Bool {
    switch runtime {
    case .claude: return advertisesFlag(help, "--tools")
    case .pi: return advertisesFlag(help, "--no-tools")
    case .codex, .opencode, .agy, .local: return false
    }
  }

  /// Qualify a Router from local evidence. Never treat Codex as eligible: a
  /// read-only sandbox can still execute `pwd`. Missing version or help fails closed.
  public static func qualifyRouter(_ evidence: RouterEvidence) -> RouterQualification {
    let version = CLIVersion.parse(evidence.versionText)
    func reject(_ reason: String) -> RouterQualification {
      RouterQualification(eligible: false, runtime: evidence.runtime, version: version, reason: reason)
    }
    if evidence.runtime == .codex || evidence.readOnlySandboxExecutedCommand {
      return reject("只读沙箱仍可执行命令，不具备无工具 Router 资格。")
    }
    guard canDisableExecutionTools(evidence.runtime) else {
      return reject("该运行时不能硬性禁用执行工具，不能充当 Router。")
    }
    guard let version else {
      return reject("无法解析 CLI 版本，未通过 Router 资格验证。")
    }
    guard helpAdvertisesToolDisable(evidence.runtime, help: evidence.helpText) else {
      return reject("CLI 帮助未声明硬性禁用执行工具的开关，不能充当 Router。")
    }
    guard evidence.protocolZeroTools else {
      return reject("协议测试未确认执行工具已全部禁用，不能充当 Router。")
    }
    return RouterQualification(
      eligible: true, runtime: evidence.runtime, version: version,
      reason: "已按 CLI 版本、帮助开关和零工具协议确认 Router 资格。")
  }

  /// Route only on the requested runtime. Never silently switch provider.
  public static func selectRouter(preferred: RuntimeKind, evidence: [RuntimeKind: RouterEvidence])
    -> RouterQualification
  {
    if let item = evidence[preferred] { return qualifyRouter(item) }
    return RouterQualification(
      eligible: false, runtime: preferred, version: nil,
      reason: noQualifiedRouterNotice)
  }

  public static func routerArguments(runtime: RuntimeKind, qualification: RouterQualification) throws
    -> [String]
  {
    guard qualification.eligible, qualification.runtime == runtime else {
      throw RuntimeFailure(qualification.reason.isEmpty ? noQualifiedRouterNotice : qualification.reason)
    }
    let flags = zeroToolArguments(runtime)
    guard !flags.isEmpty else {
      throw RuntimeFailure("该运行时不能硬性禁用执行工具，不能充当 Router。")
    }
    return flags
  }

  private static func advertisesFlag(_ help: String, _ flag: String) -> Bool {
    let escaped = NSRegularExpression.escapedPattern(for: flag)
    let pattern = "(^|[^A-Za-z0-9_-])\(escaped)([^A-Za-z0-9_-]|$)"
    return help.range(of: pattern, options: .regularExpression) != nil
  }
  public static func verification(_ runtime: RuntimeKind) -> String {
    switch runtime {
    case .local: "Qwen3 4B · MLX 本地文本单聊，无工具调用"
    case .codex: "Codex · 文本/续聊与群聊历史已验证"
    case .claude: "Claude · 文本/续聊与工具调用已验证；工具运行无需额外批准提示"
    case .pi: "Pi/omp · RPC 模式已验证：常驻回合、中途补充、图片、思考级别"
    case .opencode: "OpenCode · v2 HTTP/SSE 模式已验证：续聊、模型/思考强度切换、中途补充、图片与工具调用"
    case .agy: "Antigravity · ACP 模式已验证：续聊、模型/思考深度切换、图片与工具调用"
    }
  }
  public static func controlReason(_ runtime: RuntimeKind, available: Bool) -> String {
    guard available || runtime == .local else { return "未找到本地 CLI 前无法调整模型/思考强度。请刷新可用性。" }
    switch runtime {
    case .local: return "由 MLX 在本机运行，不需要 CLI。"
    case .codex: return "刷新会读取此 CLI 的公开模型目录。目录选项仅为宣传项，未经实机模型/强度验证。"
    case .claude: return "刷新会读取 Claude Code 的 --help 和本地模型配置。"
    case .opencode: return "刷新会连接本地 OpenCode v2 服务，读取模型列表与思考强度（variant）。"
    case .agy: return "刷新会通过 Antigravity ACP 读取可用模型与思考深度（thought_level）。"
    case .pi: return "模型与思考级别会传给 CLI；`pi --list-models` 会报告哪些模型支持思考与图片。"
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
        efforts: Array(NSOrderedSet(array: efforts)) as? [String] ?? [], isDefault: row["isDefault"] as? Bool == true)
    }
  }
  public static func loginSummary(_ result: [String: Any]) -> String {
    if result["account"] as? [String: Any] != nil { return "CLI 报告已登录；不保证可立即聊天。" }
    if result["requiresOpenaiAuth"] as? Bool == true { return "需要登录。请在终端运行 codex login。" }
    if result["requiresOpenaiAuth"] as? Bool == false { return "CLI 报告当前配置的运行时无需登录。" }
    return "无法确认登录状态；登录仍由 CLI 自行管理。"
  }
}

/// Reads `--version` and `--help` only. Never starts a chat turn or answers a permission request.
@MainActor public final class CLICapabilityProbe {
  private let versionProbe = TextCommandProbe<String>()
  private(set) var evidence: RouterEvidence?
  private let helpProbe = TextCommandProbe<String>()
  private var cancelled = false
  public init() {}
  public func start(runtime: RuntimeKind, binary: String, directory: String,
    protocolZeroTools: Bool, readOnlySandboxExecutedCommand: Bool = false,
    completion: @escaping (Result<RouterQualification, Error>) -> Void) throws {
    cancelled = false
    try versionProbe.start(binary: binary, arguments: ["--version"], directory: directory,
      timeout: .seconds(10), limit: 64 * 1024, environment: RuntimeDiscovery.launchEnvironment(runtime, binary: binary),
      unavailable: "无法读取 CLI 版本。",
      timedOut: "CLI version probe timed out.", oversized: "CLI version output exceeded its size limit.",
      parse: { $0 }) { [weak self] versionResult in
      guard let self, !self.cancelled else { return }
      switch versionResult {
      case .failure(let error): completion(.failure(error))
      case .success(let versionText):
        do {
          try self.helpProbe.start(binary: binary, arguments: ["--help"], directory: directory,
            timeout: .seconds(10), limit: 1024 * 1024, environment: RuntimeDiscovery.launchEnvironment(runtime, binary: binary),
            unavailable: "无法读取 CLI 帮助。",
            timedOut: "CLI help probe timed out.", oversized: "CLI help exceeded its size limit.",
            parse: { $0 }) { [weak self] helpResult in
            guard let self, !self.cancelled else { return }
            switch helpResult {
            case .failure(let error): completion(.failure(error))
            case .success(let helpText):
              let evidence = RouterEvidence(
                runtime: runtime, versionText: versionText, helpText: helpText,
                protocolZeroTools: protocolZeroTools,
                readOnlySandboxExecutedCommand: readOnlySandboxExecutedCommand)
              self.evidence = evidence
              completion(.success(RuntimeCapabilities.qualifyRouter(evidence)))
            }
          }
        } catch { completion(.failure(error)) }
      }
    }
  }
  public func cancel() {
    cancelled = true
    versionProbe.cancel("CLI capability probe cancelled.")
    helpProbe.cancel("CLI capability probe cancelled.")
  }
}

/// Metadata only: never starts/resumes a thread or turn, never answers a server permission request.
@MainActor public final class CodexCatalogProbe {
  private let process = OwnedProcess()
  private let buffer = NDJSONBuffer(limit: 4 * 1024 * 1024)
  private var completed = false
  private var deadline: Task<Void, Never>?
  private var directory = ""
  private var readingConfig = false
  private var pages = 0
  private var cursors = Set<String>()
  private var models: [RuntimeModel] = []
  private var login = "尚未检查登录状态"
  private var completion: (Result<([RuntimeModel], String), Error>) -> Void = { _ in }
  public init() {}
  public func start(binary: String, directory: String,
    completion: @escaping (Result<([RuntimeModel], String), Error>) -> Void) throws {
    self.directory = directory
    self.completion = completion
    try process.start(binary: binary, arguments: ["app-server", "--listen", "stdio://"],
      directory: directory, receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] _ in
        guard let self else { return }
        if readingConfig { finish(.success((models, login))) }
        else { finish(.failure(RuntimeFailure("Catalog connection closed before completion."))) }
      })
    try send(["id": 1, "method": "initialize", "params": [
      "clientInfo": ["name": "loki", "version": "0.2.0"], "capabilities": ["experimentalApi": false]]])
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      guard !Task.isCancelled else { return }
      self?.finish(.failure(RuntimeFailure("读取模型目录超时。请在终端检查 CLI 是否可用、是否已登录。")))
    }
  }
  public func cancel() { finish(.failure(RuntimeFailure("已取消读取模型目录。"))) }
  private func send(_ value: [String: Any]) throws { try process.writeJSON(value) }
  private func receive(_ bytes: Data) {
    guard !completed else { return }
    buffer.receive(bytes, while: { !completed },
      overflow: { finish(.failure(RuntimeFailure("Catalog frame too large."))) },
      invalid: { _ in finish(.failure(RuntimeFailure("Invalid CLI catalog response."))) }, handle: handle)
  }
  private func handle(_ object: [String: Any]) throws {
    if object["method"] != nil {
      if object["id"] != nil { finish(.failure(RuntimeFailure("模型目录请求了交互式权限。未发送任何批准。"))) }
      return
    }
    if readingConfig, object["id"] as? Int == 4 {
      // Older CLIs may reject config/read. Preserve their advertised default.
      let result = object["result"] as? [String: Any]
      let config = result?["config"] as? [String: Any]
      if let id = config?["model"] as? String, !id.isEmpty {
        for index in models.indices { models[index].isDefault = models[index].id == id }
      }
      finish(.success((models, login)))
      return
    }
    if object["error"] != nil {
      // Do not log provider diagnostics/account payloads.
      finish(.failure(RuntimeFailure("CLI rejected metadata discovery. Model controls remain unavailable.")))
      return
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
      } else {
        readingConfig = true
        deadline?.cancel()
        deadline = Task { [weak self] in
          try? await Task.sleep(for: .seconds(2))
          guard !Task.isCancelled, let self else { return }
          finish(.success((models, login)))
        }
        do {
          try send(["id": 4, "method": "config/read", "params": ["includeLayers": false, "cwd": directory]])
        } catch { finish(.success((models, login))) }
      }
    default: break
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

@MainActor public final class PiCatalogProbe {
  private let probe = TextCommandProbe<[RuntimeModel]>()
  public init() {}
  public func start(binary: String, directory: String,
    completion: @escaping (Result<[RuntimeModel], Error>) -> Void) throws {
    try probe.start(binary: binary, arguments: ["--list-models"], directory: directory, timeout: .seconds(20),
      limit: 4 * 1024 * 1024, environment: RuntimeDiscovery.launchEnvironment(.pi, binary: binary),
      unavailable: "无法读取 Pi 模型目录。", timedOut: "Pi model catalog timed out.",
      oversized: "Pi model catalog exceeded its size limit.", parse: Self.parse, completion: completion)
  }
  public func cancel() { probe.cancel("Pi model catalog cancelled.") }
  /// Read fixed-width column positions from the header to preserve spaces in model IDs.
  static func parse(_ text: String) -> [RuntimeModel] {
    let lines = text.components(separatedBy: "\n")
    guard let header = lines.first else { return [] }
    func column(_ name: String) -> Int? {
      guard let range = header.range(of: name) else { return nil }
      return header.distance(from: header.startIndex, to: range.lowerBound)
    }
    guard let providerColumn = column("provider"), let modelColumn = column("model"),
      let contextColumn = column("context"),
      let thinkingColumn = column("thinking") else { return [] }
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
      // Qualify duplicate model IDs by provider and keep unique saved IDs compatible.
      let ambiguous = (providers[row.id]?.count ?? 0) > 1
      let id = ambiguous ? row.provider + "/" + row.id : row.id
      guard seen.insert(id).inserted else { return nil }
      return RuntimeModel(id: id, name: ambiguous ? row.id + " · " + row.provider : row.id,
        efforts: row.thinking ? ["low", "medium", "high", "xhigh", "max"] : [],
        piSelection: PiSelection(defaultProvider: row.provider, defaultModel: row.id))
    }
  }
}

@MainActor @Observable public final class RuntimeInspector {
  public private(set) var binary: String?
  public private(set) var models: [RuntimeModel] = []
  public private(set) var claude: ClaudeCapabilities?
  public private(set) var status = "尚未检查。刷新以发现本地 CLI。"
  public private(set) var checking = false
  @ObservationIgnored private var cancelProbe: (() -> Void)?
  @ObservationIgnored private var subscriptionToken: UUID?
  @ObservationIgnored private var subscriptionKey: CacheKey?
  @ObservationIgnored private var lastRuntime: RuntimeKind?
  @ObservationIgnored private var lastBinary: String?
  @ObservationIgnored private var lastDirectory: String?
  private let coordinator: CatalogProbeCoordinator

  public init() { coordinator = .shared }
  init(coordinator: CatalogProbeCoordinator) { self.coordinator = coordinator }
  public var modelChoices: [RuntimeModel] { claude?.choices ?? models }
  private var piSelection: PiSelection?
  public var configuredDefault: RuntimeModel? {
    if let claude { return claude.choices.first { $0.id == claude.defaultID } }
    if let piSelection { return models.first { $0.piSelection == piSelection } }
    return models.first(where: \.isDefault)
  }

  public static func warmInstalledCatalogs(
    directory: String,
    runtimes: [RuntimeKind] = [.pi, .opencode, .agy],
    overrides: [RuntimeKind: String] = [:]
  ) {
    Task.detached(priority: .utility) {
      // Let the first interactive window frame paint before spawning CLI catalog probes.
      try? await Task.sleep(for: .milliseconds(800))
      RuntimeCatalogCache.shared.load()
      for runtime in runtimes where runtime != .claude && runtime != .local {
        guard let binary = RuntimeDiscovery.find(runtime, override: overrides[runtime] ?? "") else { continue }
        let key = CacheKey(runtime: runtime, binary: binary, directory: directory)
        try? await Task.sleep(for: .milliseconds(150))
        await CatalogProbeCoordinator.shared.warm(key, directory: directory)
      }
    }
  }

  public func refresh(runtime: RuntimeKind, override: String, directory: String, force: Bool = true) {
    detach()
    binary = RuntimeDiscovery.find(runtime, override: override, refresh: force)
    if binary == nil || runtime != lastRuntime || binary != lastBinary
      || (runtime == .codex && directory != lastDirectory) {
      models = []
      claude = nil
      piSelection = nil
    }
    lastRuntime = runtime
    lastBinary = binary
    lastDirectory = directory
    if runtime == .local {
      models = [RuntimeCapabilities.localModel]
      status = RuntimeCapabilities.verification(.local)
      return
    }
    guard let binary else { status = "未找到 CLI。请在「电脑」设置中指定可执行文件绝对路径，或自行安装/登录 CLI。"; return }
    if runtime == .pi { piSelection = PiSelection.read(binary: binary) }
    if runtime == .claude {
      let current = ClaudeHelpProbe()
      inspect("正在读取公开 Claude 帮助；登录由 CLI 管理，此处不检查。", launchError: "无法启动公开 Claude 帮助。", cancel: current.cancel,
        start: { try current.start(binary: binary, directory: directory, refresh: force, completion: $0) }
      ) { inspector, result in
        switch result {
        case .success(let capabilities):
          // Only cache --help in ClaudeHelpProbe. Settings can change independently.
          inspector.claude = capabilities.configured()
          inspector.status = "已读取公开帮助和本地模型配置。未检查登录。"
        case .failure:
          inspector.claude = ClaudeCapabilities(models: [], efforts: []).configured()
          inspector.status = "无法获取 Claude 帮助。已提供常用别名；也可使用 CLI 默认。"
        }
      }
      return
    }

    let key = CacheKey(runtime: runtime, binary: binary, directory: directory)
    if !force, let hit = coordinator.cache.lookup(key) {
      models = hit.entry.models
      status = hit.entry.status
      if hit.fresh { return }
    } else {
      if !force { models = [] }
      status = switch runtime {
      case .local: RuntimeCapabilities.verification(.local)
      case .pi: "正在读取 CLI 自带模型目录…"
      case .codex: "正在读取 CLI 登录状态与公开模型目录…"
      case .opencode: "正在读取 OpenCode 模型目录…"
      case .agy: "正在读取 Antigravity 模型目录…"
      case .claude: "正在读取公开 Claude 帮助…"
      }
    }
    let token = UUID()
    subscriptionKey = key
    subscriptionToken = token
    checking = true
    coordinator.subscribe(key, directory: directory, token: token) { [weak self] result in
      guard let self, subscriptionToken == token, subscriptionKey == key else { return }
      subscriptionToken = nil
      subscriptionKey = nil
      checking = false
      switch result {
      case .success(let (catalog, message)):
        if !catalog.isEmpty || models.isEmpty { models = catalog }
        status = message
      case .failure(let error):
        status = error.localizedDescription
      }
    }
  }

  private func inspect<Value>(_ progress: String, launchError: String, cancel: @escaping () -> Void,
    start: (@escaping (Result<Value, Error>) -> Void) throws -> Void,
    receive: @escaping (RuntimeInspector, Result<Value, Error>) -> Void) {
    let id = UUID()
    subscriptionToken = id
    cancelProbe = cancel
    checking = true
    status = progress
    do {
      try start { [weak self] result in
        guard let self, subscriptionToken == id else { return }
        subscriptionToken = nil
        cancelProbe = nil
        checking = false
        receive(self, result)
      }
    } catch {
      self.cancel()
      receive(self, .failure(error))
      status = launchError
    }
  }

  public func detach() { unsubscribe(cancel: false) }

  public func cancel() {
    if checking { status = "已取消目录检查。" }
    unsubscribe(cancel: true)
  }

  private func unsubscribe(cancel: Bool) {
    let token = subscriptionToken
    let stop = cancelProbe
    subscriptionToken = nil
    subscriptionKey = nil
    cancelProbe = nil
    checking = false
    if let stop {
      // Claude help is private to this inspector and has no shared catalog to populate.
      stop()
    } else if let token {
      if cancel { coordinator.cancel(token: token) }
      else { coordinator.detach(token: token) }
    }
  }

  public func reset() {
    cancel()
    lastRuntime = nil
    lastBinary = nil
    lastDirectory = nil
    binary = nil
    models = []
    claude = nil
    piSelection = nil
    status = "设置已更改。请刷新以发现能力。"
  }
}
