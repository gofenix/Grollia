import CryptoKit
import Foundation

/// A room is a group chat, not a queue: one message reaches every member, and
/// each decides for itself whether it has something worth adding.
///
/// Members answer in the order the reader arranged them. A mention names
/// exactly who answers.
public enum RoomPolicy {
  /// Current roster accompanies every turn, including resumed sessions after edits.
  /// It is metadata, not replayed message history or an invitation to schedule peers.
  public static func rosterContext(_ members: [RoomMember]) -> String {
    let roster = members.sorted { $0.position < $1.position }.compactMap { member -> String? in
      guard let agent = member.agent else { return nil }
      return "\(mention(agent)) \(agent.name) · \(agent.runtime.rawValue)"
    }.joined(separator: "\n")
    return "Current room members (in scheduling order; historical senders may have left):\n" + roster
  }

  /// The exact identity form. Protocol, not prose: it is what the selector and
  /// the roster use, and what a reader should never have to see.
  public static func mention(_ agent: Agent) -> String {
    "@{\(agent.id.uuidString.lowercased())}"
  }

  /// What the reader types and reads: the name. Only a name two members share
  /// falls back to the id form, because then the name picks nobody.
  public static func readableMention(_ agent: Agent, in members: [RoomMember]) -> String {
    let shared = members.filter {
      $0.agent?.name.lowercased() == agent.name.lowercased()
    }.count
    return shared > 1 ? mention(agent) : "@" + agent.name
  }

  /// Turns the names a reader typed into the exact ids the selector matches on.
  ///
  /// Longest name first, so a member called "Claude Code" is not split by one
  /// called "Claude". A name two members share is left untouched: guessing which
  /// one was meant would silently address the wrong bot.
  public static func canonicalized(_ text: String, members: [RoomMember]) -> String {
    let names = members.compactMap { $0.agent?.name }.filter { !$0.isEmpty }
    let counts = names.reduce(into: [String: Int]()) { $0[$1.lowercased(), default: 0] += 1 }
    var result = text
    for name in Set(names).sorted(by: { $0.count > $1.count })
    where counts[name.lowercased()] == 1 {
      guard
        let agent = members.first(where: {
          $0.agent?.name.lowercased() == name.lowercased()
        })?.agent
      else { continue }
      let pattern =
        "(?<![\\p{L}\\p{N}_-])@" + NSRegularExpression.escapedPattern(for: name)
        + "(?![\\p{L}\\p{N}_-])"
      result = result.replacingOccurrences(
        of: pattern, with: mention(agent), options: [.regularExpression, .caseInsensitive])
    }
    return result
  }

  /// The readable form of a stored line: exact ids become names again.
  ///
  /// Only names that identify one bot are used. Rewriting `@{id}` to a name two
  /// members share would make the line claim something it never said.
  public static func readable(_ text: String, names: [UUID: String]) -> String {
    guard text.contains("@{") else { return text }
    var result = text
    for (id, name) in names {
      result = result.replacingOccurrences(
        of: "@{\(id.uuidString.lowercased())}", with: "@" + name, options: .caseInsensitive)
    }
    return result
  }

  /// The ids whose names identify them on their own, for `readable`.
  public static func unambiguousNames(_ agents: [Agent]) -> [UUID: String] {
    let counts = agents.reduce(into: [String: Int]()) { $0[$1.name.lowercased(), default: 0] += 1 }
    return agents.reduce(into: [UUID: String]()) { result, agent in
      guard counts[agent.name.lowercased()] == 1, !agent.name.isEmpty else { return }
      result[agent.id] = agent.name
    }
  }

  /// Everyone in the room, in the order the reader arranged them.
  ///
  /// Selection used to score members by "domain" keywords and let the best match
  /// answer first. That moved the decision of who is relevant from the member to
  /// a word list on a settings page. Every member is still asked, in room order,
  /// and each one decides for itself whether it has something to add.
  ///
  /// A mention is the exception. It names exactly who speaks, so a reader can
  /// still ask one member without the others weighing in.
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
      }.map { $0 }
    }
    return ordered
  }

  public static func normalized(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

}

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
  public static func key(
    _ agent: Agent, directory: String, binary: String, runtime: RuntimeKind? = nil
  ) -> String {
    let runtime = runtime ?? agent.runtime
    var values = [
      agent.id.uuidString, agent.name, runtime.rawValue, agent.instructions,
      agent.domain, agent.model, agent.effort, agent.permissionMode, directory, binary,
    ]
    if runtime == .claude && !agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      values.append("claude-append-instructions-v1")
    }
    // Memory and topics inject as prompt context; they must not kill the CLI
    // session fingerprint, or every tidy would force a cold restart ("amnesia").
    return fingerprint(values)
  }

  /// Identity of a conversation apart from which runtime is answering it.
  /// A runtime switch can resume; an instructions or directory change cannot.
  public static func continuityKey(_ agent: Agent, directory: String, binary: String) -> String {
    let values = [
      agent.id.uuidString, agent.name, agent.instructions, agent.domain, agent.model,
      agent.effort, agent.permissionMode, directory, binary,
    ]
    return fingerprint(values)
  }

  private static func fingerprint(_ values: [String]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: values)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func transcript(
    _ messages: [Message], body: (Message) -> String = { $0.text }
  ) -> String {
    messages.filter { !$0.hidden }.map { message in
      let reaction = message.reaction.map { " 〔主人回应：\($0)〕" } ?? ""
      let state = message.run.map { " (" + $0.status.rawValue + ")" } ?? ""
      return
        "[\(message.sequence) \(message.senderName ?? message.role.rawValue)\(state)] \(body(message))\(reaction)"
    }.joined(separator: "\n")
  }

  /// The turn's words, with the quoted message and any handed-over files in front.
  ///
  /// The quote goes first because it is the thing the sentence answers; a reader
  /// who wrote "make this shorter" under an old paragraph means that paragraph.
  public static func composed(_ text: String, quoting quoted: Message?, files: [String]) -> String {
    var parts: [String] = []
    if let quoted {
      let preview = quoted.quotePreviewText
      if !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        parts.append(QuotedText.blockquote(preview).trimmingCharacters(in: .newlines))
      }
    }
    if !files.isEmpty {
      parts.append("Attached files (read them yourself if needed): " + files.joined(separator: ", "))
    }
    if !text.isEmpty { parts.append(text) }
    return parts.joined(separator: "\n\n")
  }
}
