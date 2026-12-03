import Foundation

public struct ClaudeCapabilities: Equatable, Sendable {
  public var models: [String]
  public var efforts: [String]
  public var supportsAppendSystemPrompt: Bool = false
  /// Stable aliases offered when `--help` does not list model names.
  public static let fallbackModels = ["sonnet", "opus", "haiku"]
  public static let fallbackEfforts = ["low", "medium", "high", "max"]

  public static func parse(help: String) -> Self {
    func section(_ flag: String) -> String {
      let lines = help.components(separatedBy: "\n")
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

  /// Fills empty catalogs so Settings still shows real Claude aliases.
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
  private let process = OwnedProcess()
  private var output = Data()
  private var terminal = false
  private var timeout: Task<Void, Never>?
  private var completion: (Result<ClaudeCapabilities, Error>) -> Void = { _ in }
  public init() {}
  public func start(binary: String, directory: String,
    completion: @escaping (Result<ClaudeCapabilities, Error>) -> Void) throws {
    self.completion = completion
    try process.start(binary: binary, arguments: ["--help"], directory: directory,
      receive: { [weak self] data in
        guard let self, !self.terminal else { return }
        self.output.append(data)
        if self.output.count > 1024 * 1024 { self.finish(.failure(RuntimeFailure("CLI help exceeded its size limit."))) }
      }, exited: { [weak self] code in
        guard let self, !self.terminal else { return }
        guard code == 0, let text = String(data: self.output, encoding: .utf8) else {
          self.finish(.failure(RuntimeFailure("无法读取公开 Claude 帮助。"))); return
        }
        self.finish(.success(ClaudeCapabilities.parse(help: text)))
      })
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(10))
      guard !Task.isCancelled else { return }
      self?.finish(.failure(RuntimeFailure("Public Claude help timed out.")))
    }
  }
  public func cancel() { finish(.failure(RuntimeFailure("Claude help check cancelled."))) }
  private func finish(_ result: Result<ClaudeCapabilities, Error>) {
    guard !terminal else { return }
    terminal = true; timeout?.cancel(); process.stop(); output = Data()
    let callback = completion; completion = { _ in }; callback(result)
  }
}
