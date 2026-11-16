import CryptoKit
import Foundation

/// Deterministic lexical candidate selection, not a semantic relevance model.
/// The selected local agent decides whether it has a useful new contribution.
public enum RoomPolicy {
  /// Current roster accompanies every turn, including resumed sessions after edits.
  /// It is metadata, not replayed message history or an invitation to schedule peers.
  public static func rosterContext(_ members: [RoomMember]) -> String {
    let roster = members.sorted { $0.position < $1.position }.compactMap { member -> String? in
      guard let agent = member.agent else { return nil }
      return "\(mention(agent)) \(agent.name) · \(agent.runtime.rawValue) · \(agent.domain)"
    }.joined(separator: "\n")
    return "Current room members (in scheduling order; historical senders may have left):\n" + roster
  }

  public static func mention(_ agent: Agent) -> String {
    "@{\(agent.id.uuidString.lowercased())}"
  }

  public static func select(_ text: String, members: [RoomMember]) -> [RoomMember] {
    let ordered = members.sorted { $0.position < $1.position }
    let names = ordered.compactMap { $0.agent?.name.lowercased() }
    let mentions = text.matches(of: /(?:^|\s)@\{([0-9a-fA-F-]+)\}|(?:^|\s)@([\p{L}\p{N}_-]+)/)
    if !mentions.isEmpty {
      return ordered.filter { member in
        guard let agent = member.agent else { return false }
        return mentions.contains { match in
          if let id = match.output.1 { return id.lowercased() == agent.id.uuidString.lowercased() }
          let name = String(match.output.2 ?? "").lowercased()
          return name == agent.name.lowercased() && names.filter { $0 == name }.count == 1
        }
      }.prefix(2).map { $0 }
    }
    let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    return ordered.filter {
      guard let agent = $0.agent else { return false }
      let domains = agent.domain.lowercased().split { !$0.isLetter && !$0.isNumber }.map(
        String.init)
      return domains.contains("general") || !words.isDisjoint(with: domains)
    }.prefix(1).map { $0 }
  }

  public static func normalized(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }
}

/// Best-effort minimization for stored traces/errors. Never reads real secrets.
public enum TracePrivacy {
  public static func redact(_ text: String) -> String { scrub(text, limit: 8192) }
  public static func scrub(_ text: String, limit: Int?) -> String {
    var result = text
    for pattern in [
      #"(?im)^\s*(?:authorization|cookie|set-cookie)\s*:[^\r\n]*"#,
      #"(?i)\b(bearer\s+)[^\s\"']+"#,
      #"(?i)\b(?:sk|ghp|github_pat)-?[A-Za-z0-9_\-]{16,}"#,
      #"(?i)(?:api[_-]?key|access[_-]?token|refresh[_-]?token|password|secret|authorization|cookie)\s*[\"']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;"'}]+)"#,
      #"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----"#,
    ] {
      result = result.replacingOccurrences(
        of: pattern, with: "[REDACTED]", options: .regularExpression)
    }
    return limit.map { String(result.prefix($0)) } ?? result
  }
}

public enum SessionContext {
  public static func key(_ agent: Agent, directory: String, binary: String) -> String {
    var values = [
      agent.id.uuidString, agent.name, agent.runtime.rawValue, agent.instructions,
      agent.domain, agent.model, agent.effort, directory, binary,
    ]
    if agent.runtime == .claude && !agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      values.append("claude-append-instructions-v1")
    }
    let data = try! JSONSerialization.data(withJSONObject: values)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func transcript(_ messages: [Message]) -> String {
    messages.filter { !$0.hidden }.map { message in
      let state = message.run.map { " (" + $0.status.rawValue + ")" } ?? ""
      return
        "[\(message.sequence) \(message.senderName ?? message.role.rawValue)\(state)] \(message.text)"
    }.joined(separator: "\n")
  }
}
