import Foundation

public struct ClaudeCapabilities: Equatable, Sendable {
  public var models: [String]
  public var efforts: [String]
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
  public func permits(model: String, effort: String) -> Bool {
    let knownModels = models.isEmpty ? Self.fallbackModels : models
    let knownEfforts = efforts.isEmpty ? Self.fallbackEfforts : efforts
    let modelOK = model.isEmpty || knownModels.contains(model) || Self.fallbackModels.contains(model)
    let effortOK = effort.isEmpty || knownEfforts.contains(effort) || Self.fallbackEfforts.contains(effort)
    return modelOK && effortOK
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
