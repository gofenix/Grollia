import Foundation

struct ClaudeModelSettings {
  let json: [String: Any]?
  private let environment: [String: String]

  init(settings: Data?, environment: [String: String]) {
    self.environment = environment
    json = settings.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }

  static func read(_ environment: [String: String]) -> Data? {
    let directory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.claude"
    let file = URL(filePath: (directory as NSString).expandingTildeInPath).appending(path: "settings.json")
    return try? Data(contentsOf: file)
  }

  func clean(_ value: Any?) -> String? {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty, !text.contains("\0") else { return nil }
    return text
  }

  func setting(_ key: String) -> String? {
    clean(environment[key]) ?? clean((json?["env"] as? [String: Any])?[key])
  }

  var defaultID: String? { setting("ANTHROPIC_MODEL") ?? clean(json?["model"]) }

  func aliasTarget(_ id: String) -> String? {
    let base = id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
    guard ClaudeCapabilities.fallbackModels.contains(base) else { return nil }
    return setting("ANTHROPIC_DEFAULT_\(base.uppercased())_MODEL")
  }
}

public struct ClaudeCapabilities: Equatable, Sendable {
  public var models: [String]
  public var efforts: [String]
  private(set) var names: [String: String] = [:]
  private(set) var modelEfforts: [String: [String]] = [:]
  private(set) var defaultID: String?
  public var supportsAppendSystemPrompt: Bool = false
  public static let fallbackModels = ["sonnet", "opus", "haiku"]
  public static let fallbackEfforts = ["low", "medium", "high", "max"]
  public static func parse(help: String) -> Self {
    let lines = help.components(separatedBy: "\n")
    func section(_ flag: String) -> String {
      guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(flag + " ") }) else { return "" }
      return lines[(start + 1)...].prefix(while: { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("--") && !$0.hasPrefix("  -") }).reduce(lines[start]) { $0 + " " + $1 }
    }
    let model = section("--model")
    let aliases = model.matches(of: /'([A-Za-z0-9_-]+)'/).map { String($0.1) }
    let effort = section("--effort")
    let values = effort.firstMatch(of: /\(([a-z, ]+)\)/)?.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
    return Self(models: Array(NSOrderedSet(array: aliases)) as? [String] ?? [], efforts: values.filter { !$0.isEmpty },
      supportsAppendSystemPrompt: !section("--append-system-prompt").isEmpty)
  }
  public func withSettingsFallbacks() -> Self {
    var copy = self
    if copy.models.isEmpty { copy.models = Self.fallbackModels }
    if copy.efforts.isEmpty { copy.efforts = Self.fallbackEfforts }
    return copy
  }
  var choices: [RuntimeModel] {
    models.map { RuntimeModel(id: $0, name: names[$0] ?? $0.capitalized, efforts: modelEfforts[$0] ?? efforts) }
  }

  func configured(settings: Data?, environment: [String: String]) -> Self {
    let config = ClaudeModelSettings(settings: settings, environment: environment)
    let declarations = config.setting("CLAUDE_CODE_MODEL_CAPABILITIES") ?? ""
    var flags: [String: Set<String>] = [:]
    for entry in declarations.split(separator: ";") {
      let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2 else { continue }
      flags[pair[0].trimmingCharacters(in: .whitespaces)] = Set(pair[1].split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      })
    }
    var copy = withSettingsFallbacks()
    let aliases = copy.models
    copy.models = []
    copy.defaultID = config.defaultID
    func add(_ id: String, label: String? = nil) {
      guard !copy.models.contains(id) else { return }
      copy.models.append(id)
      let alias = aliases.contains(id) || Self.fallbackModels.contains(id)
      copy.names[id] = label ?? (alias ? id.capitalized : id)
      // Context suffixes are part of --model, but capabilities can refer to the base ID.
      let base = id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
      let target = config.aliasTarget(base)
      let targetFlags = target.flatMap { name in
        flags[name] ?? (name.hasSuffix("[1m]") ? flags[String(name.dropLast(4))] : nil)
      }
      if let capabilities = flags[id] ?? flags[base] ?? targetFlags {
        copy.modelEfforts[id] = copy.efforts.filter { level in
          switch level {
          case "low", "medium", "high": return capabilities.contains("effort")
          case "xhigh", "max": return capabilities.contains(level + "_effort")
          default: return false
          }
        }
      } else if !alias || target.map({ $0 != base && !$0.hasPrefix("claude-") }) == true {
        copy.modelEfforts[id] = []
      }
    }
    let picker = config.json?["modelPicker"] as? [String: Any]
    for case let option as [String: Any] in picker?["options"] as? [Any] ?? [] {
      if let id = config.clean(option["model"]) { add(id, label: config.clean(option["label"])) }
    }
    if let id = copy.defaultID { add(id) }
    for id in aliases { add(id) }
    return copy
  }

  func configured(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
    return configured(settings: ClaudeModelSettings.read(environment), environment: environment)
  }

  public func permits(model: String, effort: String) -> Bool {
    let knownModels = models.isEmpty ? Self.fallbackModels : models
    let knownEfforts = efforts.isEmpty ? Self.fallbackEfforts : efforts
    let modelOK = model.isEmpty || knownModels.contains(model) || Self.fallbackModels.contains(model)
    let effortOK = effort.isEmpty || knownEfforts.contains(effort) || Self.fallbackEfforts.contains(effort)
    guard modelOK && effortOK else { return false }
    let id = model.isEmpty ? defaultID : model
    guard !effort.isEmpty, let id, let allowed = modelEfforts[id] else { return true }
    return allowed.contains(effort)
  }
}

/// Public --help only. No account/config/provider calls; bounded owned process.
@MainActor public final class ClaudeHelpProbe {
  private struct CachedHelp {
    let identity: ExecutableIdentity
    let capabilities: ClaudeCapabilities
  }
  private static var cache: [String: CachedHelp] = [:]
  private var probe: TextCommandProbe<ClaudeCapabilities>?
  private var finished = false
  public init() {}
  public func start(binary: String, directory: String, refresh: Bool = false,
    completion: @escaping (Result<ClaudeCapabilities, Error>) -> Void) throws {
    guard !finished, probe == nil else { return }
    let identity = ExecutableIdentity(binary)
    if !refresh, let identity, let cached = Self.cache[identity.path], cached.identity == identity {
      finished = true
      completion(.success(cached.capabilities))
      return
    }
    // Allocate process state only after a cache miss.
    let current = TextCommandProbe<ClaudeCapabilities>()
    probe = current
    do {
      try current.start(binary: binary, arguments: ["--help"], directory: directory, timeout: .seconds(10),
        limit: 1024 * 1024, unavailable: "无法读取公开 Claude 帮助。", timedOut: "Public Claude help timed out.",
        oversized: "CLI help exceeded its size limit.", parse: ClaudeCapabilities.parse(help:)) { [weak self] result in
        self?.finished = true
        self?.probe = nil
        if case .success(let capabilities) = result, let identity, ExecutableIdentity(binary) == identity {
          if Self.cache.count >= 64 { Self.cache.removeAll(keepingCapacity: true) }
          Self.cache[identity.path] = CachedHelp(identity: identity, capabilities: capabilities)
        }
        completion(result)
      }
    } catch {
      probe = nil
      throw error
    }
  }

  public func cancel() {
    finished = true
    probe?.cancel("Claude help check cancelled.")
  }
}
