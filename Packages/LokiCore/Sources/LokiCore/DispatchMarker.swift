import Foundation

public enum ExplicitCommand: Equatable, Sendable {
  case start(String)
  case stop(UUID, expectedRevision: Int?)
  case steer(UUID, note: String, expectedRevision: Int?)
  case revise(UUID, task: String, expectedRevision: Int?)
  case retry(UUID, expectedRevision: Int?)
  case status(UUID?)

  /// Only a whole message that starts with `/loki` is a command. Mentions inside
  /// quotes, history or ordinary sentences stay chat.
  public static func parse(_ text: String) -> ExplicitCommand? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.split(whereSeparator: \.isWhitespace).first == "/loki" else { return nil }
    let rest = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rest.isEmpty else { return .status(nil) }
    let parts = rest.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
    let verb = parts[0].lowercased()
    let tail = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
    switch verb {
    case "start", "task":
      return tail.isEmpty ? nil : .start(tail)
    case "status":
      if tail.isEmpty { return .status(nil) }
      return UUID(uuidString: tail).map { .status($0) }
    case "stop", "cancel":
      return parseTarget(tail).map { .stop($0.id, expectedRevision: $0.revision) }
    case "retry":
      return parseTarget(tail).map { .retry($0.id, expectedRevision: $0.revision) }
    case "steer":
      guard let parsed = parseTargetAndBody(tail) else { return nil }
      return .steer(parsed.id, note: parsed.body, expectedRevision: parsed.revision)
    case "revise":
      guard let parsed = parseTargetAndBody(tail) else { return nil }
      return .revise(parsed.id, task: parsed.body, expectedRevision: parsed.revision)
    default:
      return nil
    }
  }

  var targetID: UUID? {
    switch self {
    case .start, .status: nil
    case .stop(let id, _), .retry(let id, _), .steer(let id, _, _), .revise(let id, _, _): id
    }
  }

  private static func parseTarget(_ tail: String) -> (id: UUID, revision: Int?)? {
    let tokens = tail.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let id = tokens.first.flatMap(UUID.init(uuidString:)) else { return nil }
    let revision = tokens.dropFirst().first.flatMap(Int.init)
    if tokens.count > 2 { return nil }
    if tokens.count == 2 && revision == nil { return nil }
    return (id, revision)
  }

  private static func parseTargetAndBody(_ tail: String) -> (id: UUID, revision: Int?, body: String)? {
    let tokens = tail.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
      .map(String.init)
    guard tokens.count >= 2, let id = UUID(uuidString: tokens[0]) else { return nil }
    if tokens.count == 3, let revision = Int(tokens[1]), !tokens[2].isEmpty {
      return (id, revision, tokens[2])
    }
    let body = tokens.dropFirst().joined(separator: " ")
    guard !body.isEmpty else { return nil }
    return (id, nil, body)
  }
}
