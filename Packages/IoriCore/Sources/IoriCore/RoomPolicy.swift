import CryptoKit
import Foundation

/// A room is a group chat, not a queue: one message reaches every member, and
/// each decides for itself whether it has something worth adding.
///
/// Who speaks first is lexical, not semantic: the member whose domain words
/// appear in the message answers before the rest. A mention overrides that and
/// names exactly who answers.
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

  /// Everyone in the room, most relevant first.
  ///
  /// Selection used to pick one winner, which turned every room into a queue
  /// where the same member always answered. It now only *orders*: every member is
  /// a candidate, and the member whose domain words appear in the message takes
  /// its turn first. The rest read that reply before answering, and each one
  /// declines with `GROLLIA_SILENT` when it has nothing new to say.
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
    let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    // `general` accepts every topic, so it is never dropped and never promoted:
    // it keeps its scheduling position among the equally relevant.
    return ordered
      .compactMap { member -> (score: Int, position: Int, member: RoomMember)? in
        guard let agent = member.agent else { return nil }
        let domains = agent.domain.lowercased()
          .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return (domains.filter { words.contains($0) }.count, member.position, member)
      }
      .sorted { $0.score == $1.score ? $0.position < $1.position : $0.score > $1.score }
      .map { $0.member }
  }

  public static func normalized(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

  /// Removes a handoff line from a finished reply and returns what it asked for.
  ///
  /// The marker is protocol, so it is cut out of the text the reader sees. Only
  /// the last one counts: a model that writes two meant the later one.
  ///
  /// The members matter because a bot's name can contain a space: without them
  /// "Claude Code" reads as member "Claude" handing off the task "Code …". A
  /// known name is therefore consumed whole, longest first.
  public static func takeHandoff(from text: inout String, members: [RoomMember] = []) -> Handoff?
  {
    let marker = "GROLLIA_HANDOFF:"
    let names = members.compactMap { $0.agent?.name }.filter { !$0.isEmpty }
    var found: Handoff?
    var kept: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let string = String(line)
      guard let range = string.range(of: marker, options: .caseInsensitive) else {
        kept.append(string)
        continue
      }
      var rest = string[range.upperBound...].trimmingCharacters(in: .whitespaces)
      if rest.hasPrefix("@") { rest.removeFirst() }
      // A known name wins over the token rule, so "Claude Code" stays one name.
      let name =
        names.sorted { $0.count > $1.count }.first { candidate in
          guard rest.hasPrefix(candidate) else { return false }
          let after = rest.dropFirst(candidate.count)
          return after.isEmpty || after.first == " " || after.first == "\t"
        }
      let target: String
      if let name {
        target = name
        rest = rest.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
      } else if rest.hasPrefix("{"), let close = rest.firstIndex(of: "}") {
        target = String(rest[rest.index(after: rest.startIndex)..<close])
        rest = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
      } else {
        let token = rest.prefix { !$0.isWhitespace }
        target = String(token)
        rest = rest.dropFirst(token.count).trimmingCharacters(in: .whitespaces)
      }
      guard !target.isEmpty else {
        kept.append(string)
        continue
      }
      found = Handoff(agentID: UUID(uuidString: target), name: target, task: rest)
    }
    if found != nil {
      text = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return found
  }
}

/// Who a reply asked to take over, and what they were asked to do.
public struct Handoff: Equatable, Sendable {
  /// Set when the model used the canonical `@{uuid}` form.
  public let agentID: UUID?
  /// The name as written, used when only a plain `@Name` was given.
  public let name: String
  public let task: String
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
  public static func key(
    _ agent: Agent, directory: String, binary: String, runtime: RuntimeKind? = nil
  ) -> String {
    let runtime = runtime ?? agent.runtime
    var values = [
      agent.id.uuidString, agent.name, runtime.rawValue, agent.instructions,
      agent.domain, agent.model, agent.effort, directory, binary,
    ]
    if runtime == .claude && !agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      values.append("claude-append-instructions-v1")
    }
    appendMemory(agent.memory, to: &values)
    appendTopics(agent.memoryTopics, to: &values)
    return fingerprint(values)
  }

  /// Identity of a conversation apart from which runtime is answering it.
  /// A runtime switch can resume; an instructions or directory change cannot.
  public static func continuityKey(_ agent: Agent, directory: String, binary: String) -> String {
    var values = [
      agent.id.uuidString, agent.name, agent.instructions, agent.domain, agent.model,
      agent.effort, directory, binary,
    ]
    appendMemory(agent.memory, to: &values)
    appendTopics(agent.memoryTopics, to: &values)
    return fingerprint(values)
  }

  /// Empty memory stays out of the fingerprint, so a bot that has never stored
  /// any keeps the session it already has.
  private static func appendMemory(_ memory: String, to values: inout [String]) {
    let memory = memory.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !memory.isEmpty else { return }
    values.append("memory-v1")
    values.append(memory)
  }

  /// Empty topics stay out, same as memory. The archive is never part of a session.
  private static func appendTopics(_ topics: [String: String], to values: inout [String]) {
    let text = BotTidy.topicText(topics).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    values.append("topics-v1")
    values.append(text)
  }

  private static func fingerprint(_ values: [String]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: values)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func transcript(
    _ messages: [Message], body: (Message) -> String = { $0.text }
  ) -> String {
    messages.filter { !$0.hidden }.map { message in
      let state = message.run.map { " (" + $0.status.rawValue + ")" } ?? ""
      return
        "[\(message.sequence) \(message.senderName ?? message.role.rawValue)\(state)] \(body(message))"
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
