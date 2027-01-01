import Foundation

public struct NewBotDefaults: Equatable {
  public let runtime: RuntimeKind
  public let selection: HarnessModelSelection
  static let availableRuntimes: [RuntimeKind] = [.pi, .opencode, .agy]

  /// The workspace supplies direct and group threads in descending update order.
  @MainActor public static func resolve(selected: ChatThread?, recent: [ChatThread],
    binary: (RuntimeKind) -> String? = { RuntimeDiscovery.find($0) }) -> Self {
    func defaults(for thread: ChatThread) -> Self? {
      guard thread.kind == .direct, !thread.archived, let bot = thread.agent, bot.enabled else { return nil }
      if bot.runtime == .local { return Self(runtime: .local, selection: bot.modelSelection(for: .local)) }
      guard availableRuntimes.contains(bot.runtime), let path = binary(bot.runtime) else { return nil }
      // A different executable can have its own model catalog. New bots never inherit overrides.
      if !thread.binaryPath.isEmpty,
        URL(fileURLWithPath: thread.binaryPath).resolvingSymlinksInPath()
          != URL(fileURLWithPath: path).resolvingSymlinksInPath() { return nil }
      return Self(runtime: bot.runtime, selection: bot.modelSelection(for: bot.runtime))
    }
    if let selected, let value = defaults(for: selected) { return value }
    for thread in recent where thread.id != selected?.id {
      if let value = defaults(for: thread) { return value }
    }
    let installed = availableRuntimes.first { binary($0) != nil }
    return Self(runtime: installed ?? .pi, selection: .init())
  }
}
