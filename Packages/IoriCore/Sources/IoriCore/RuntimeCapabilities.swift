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
    case .codex: "Codex · 文本/续聊与群聊历史已验证"
    case .claude: "Claude · 文本/续聊与工具调用已验证；工具运行无需额外批准提示"
    case .pi: "Pi/omp · RPC 模式已验证：常驻回合、中途补充、图片、思考级别"
    case .agy: "agy · 适配器未验证；打印权限契约尚未解决"
    }
  }
  public static func controlReason(_ runtime: RuntimeKind, available: Bool) -> String {
    guard available else { return "未找到本地 CLI 前无法调整模型/思考强度。请刷新可用性。" }
    switch runtime {
    case .codex: return "刷新会读取此 CLI 的公开模型目录。目录选项仅为宣传项，未经实机模型/强度验证。"
    case .claude: return "刷新会读取已安装的公开 --help。仅提供已宣传的别名/强度；模型与强度组合需实机验证。"
    case .agy: return "CLI 帮助支持 --model/--effort；在权限互通验证完成前，适配器控件仍不可用。"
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
        efforts: Array(NSOrderedSet(array: efforts)) as? [String] ?? [])
    }
  }
  public static func loginSummary(_ result: [String: Any]) -> String {
    if result["account"] as? [String: Any] != nil { return "CLI 报告已登录；不保证可立即聊天。" }
    if result["requiresOpenaiAuth"] as? Bool == true { return "需要登录。请在终端运行 codex login。" }
    if result["requiresOpenaiAuth"] as? Bool == false { return "CLI 报告当前配置的运行时无需登录。" }
    return "无法确认登录状态；登录仍由 CLI 自行管理。"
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
  private var login = "尚未检查登录状态"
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
      self?.finish(.failure(RuntimeFailure("读取模型目录超时。请在终端检查 CLI 是否可用、是否已登录。")))
    }
  }
  public func cancel() { finish(.failure(RuntimeFailure("已取消读取模型目录。"))) }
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
            finish(.failure(RuntimeFailure("模型目录请求了交互式权限。未发送任何批准。")))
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
          self.finish(.failure(RuntimeFailure("无法读取 Pi 模型目录。")))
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
  public private(set) var status = "尚未检查。刷新以发现本地 CLI。"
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
    guard let binary else { status = "未找到 CLI。请在「电脑」设置中指定可执行文件绝对路径，或自行安装/登录 CLI。"; return }
    if runtime == .claude {
      checking = true
      status = "正在读取公开 Claude 帮助；登录由 CLI 管理，此处不检查。"
      let current = ClaudeHelpProbe()
      helpProbe = current
      do {
        try current.start(binary: binary, directory: directory) { [weak self] result in
          guard let self, self.helpProbe === current else { return }
          self.helpProbe = nil; self.checking = false
          switch result {
          case .success(let capabilities):
            self.claude = capabilities.withSettingsFallbacks()
            self.status = "已读取公开帮助。未检查登录；已宣传选项不保证模型权限。"
          case .failure:
            self.claude = ClaudeCapabilities(
              models: ClaudeCapabilities.fallbackModels,
              efforts: ClaudeCapabilities.fallbackEfforts)
            self.status = "无法获取 Claude 帮助。已提供常用别名；也可使用 CLI 默认。"
          }
        }
      } catch { current.cancel(); status = "无法启动公开 Claude 帮助。" }
      return
    }
    if runtime == .pi {
      checking = true
      status = "正在读取 CLI 自带模型目录…"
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
            self.status = "无法获取模型目录。仅支持运行时默认项。"
          }
        }
      } catch {
        checking = false
        status = "无法启动 Pi 模型目录。"
      }
      return
    }
    guard runtime == .codex else {
      status = "已找到可执行文件。未检查登录；请在 CLI 中管理登录。"
      return
    }
    checking = true
    status = "正在读取 CLI 登录状态与公开模型目录…"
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
    } catch { current.cancel(); status = "无法开始 CLI 元数据探测。请检查可执行文件/工作目录。" }
  }
  public func cancel() {
    if checking { status = "已取消目录检查。" }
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
  public func reset() { cancel(); binary = nil; models = []; claude = nil; status = "设置已更改。请刷新以发现能力。" }
}
