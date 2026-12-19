import CryptoKit
import Darwin
import Foundation

public enum RoomPolicy {
  /// Send the latest roster even when resuming a session.
  public static func rosterContext(_ members: [RoomMember]) -> String {
    let roster = members.sorted { $0.position < $1.position }.compactMap { member -> String? in
      guard let agent = member.agent else { return nil }
      return "\(mention(agent)) \(agent.name) · \(agent.runtime.rawValue)"
    }.joined(separator: "\n")
    return "Current room members (in scheduling order; historical senders may have left):\n" + roster
  }
  public static func mention(_ agent: Agent) -> String { MentionAddress.exact(agent.id) }
  public static func readableMention(_ agent: Agent, in members: [RoomMember]) -> String {
    MentionAddress.readable(agent.id, name: agent.name, among: members.compactMap { $0.agent?.name })
  }
  public static func canonicalized(_ text: String, members: [RoomMember]) -> String {
    MentionAddress.canonicalized(text, candidates: members.compactMap {
      $0.agent.map { ($0.id, $0.name, $0.name.count) }
    })
  }
  /// Rewrite only IDs whose names still identify one bot.
  public static func readable(_ text: String, names: [UUID: String]) -> String {
    guard text.contains("@{") else { return text }
    var result = text
    for (id, name) in names {
      result = result.replacingOccurrences(
        of: MentionAddress.exact(id), with: "@" + name, options: .caseInsensitive)
    }
    return result
  }
  public static func unambiguousNames(_ agents: [Agent]) -> [UUID: String] {
    let counts = MentionAddress.counts(agents.map(\.name))
    return agents.reduce(into: [UUID: String]()) { result, agent in
      guard counts[agent.name.lowercased()] == 1, !agent.name.isEmpty else { return }
      result[agent.id] = agent.name
    }
  }
  public static func select(_ text: String, members: [RoomMember]) -> [RoomMember] {
    let ordered = members.sorted { $0.position < $1.position }
    let mentions = text.matches(of: /(?:^|\s)@\{([0-9a-fA-F-]+)\}|(?:^|\s)@([\p{L}\p{N}_-]+)/)
    guard !mentions.isEmpty else { return ordered }
    let ids = Set(mentions.compactMap { $0.output.1?.lowercased() })
    let names = Set(mentions.compactMap { $0.output.2?.lowercased() })
    let counts = MentionAddress.counts(ordered.compactMap { $0.agent?.name })
    return ordered.filter { member in
      guard let agent = member.agent else { return false }
      let name = agent.name.lowercased()
      return ids.contains(agent.id.uuidString.lowercased()) || (names.contains(name) && counts[name] == 1)
    }
  }
  public static func normalized(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }
}

public enum TracePrivacy {
  private static let regexes = [
    #"(?im)^\s*(?:authorization|cookie|set-cookie)\s*:[^\r\n]*"#,
    #"(?i)\b(bearer\s+)[^\s\"']+"#,
    #"(?i)\b(?:sk|ghp|github_pat)-?[A-Za-z0-9_\-]{16,}"#,
    #"(?i)(?:api[_-]?key|access[_-]?token|refresh[_-]?token|password|secret|authorization|cookie)\s*[\"']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;"'}]+)"#,
    #"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----"#,
  ].map { try! NSRegularExpression(pattern: $0) }
  public static func redact(_ text: String) -> String { scrub(text, limit: 8192) }
  /// Use all redaction patterns for Unicode or interior NULs.
  private static func candidates(in text: String) -> UInt8 {
    guard text.utf8.count == text.utf16.count else { return 0b11111 }
    return text.withCString { bytes in
      guard strlen(bytes) == text.utf8.count else { return 0b11111 }
      var mask: UInt8 = 0
      let header = strcasestr(bytes, "authorization") != nil || strcasestr(bytes, "cookie") != nil
      if header, strchr(bytes, 58) != nil { mask |= 1 << 0 }
      if strcasestr(bytes, "bearer") != nil { mask |= 1 << 1 }
      if strcasestr(bytes, "sk") != nil || strcasestr(bytes, "ghp") != nil
        || strcasestr(bytes, "github_pat") != nil { mask |= 1 << 2 }
      if strpbrk(bytes, ":=") != nil,
        header || strcasestr(bytes, "key") != nil || strcasestr(bytes, "token") != nil
          || strcasestr(bytes, "password") != nil || strcasestr(bytes, "secret") != nil
      { mask |= 1 << 3 }
      if strstr(bytes, "-----BEGIN") != nil { mask |= 1 << 4 }
      return mask
    }
  }

  public static func scrub(_ text: String, limit: Int?) -> String {
    let mask = candidates(in: text)
    guard mask != 0 else {
      if let limit, text.utf16.count > limit { return String(text.prefix(limit)) }
      return text
    }
    let clean: String
    if mask.nonzeroBitCount == 1 {
      clean = regexes[mask.trailingZeroBitCount].stringByReplacingMatches(in: text,
        range: NSRange(location: 0, length: text.utf16.count), withTemplate: "[REDACTED]")
    } else {
      let result = NSMutableString(string: text)
      for (index, regex) in regexes.enumerated() where mask & (1 << index) != 0 {
        regex.replaceMatches(in: result, range: NSRange(location: 0, length: result.length),
          withTemplate: "[REDACTED]")
      }
      clean = result as String
    }
    guard let limit, clean.utf16.count > limit else { return clean }
    return String(clean.prefix(limit))
  }
}

public enum SessionContext {
  public static func key(
    _ agent: Agent, directory: String, binary: String, runtime: RuntimeKind? = nil,
    legacySelection: HarnessModelSelection? = nil) -> String {
    let runtime = runtime ?? agent.runtime
    // A model change can require a new process without changing the native conversation.
    let selection = legacySelection ?? (runtime == .agy ? agent.modelSelection(for: runtime) : .init())
    var values = [
      agent.id.uuidString, agent.name, runtime.rawValue, agent.instructions,
      agent.domain, selection.model, selection.effort, agent.permissionMode, directory, binary,
    ]
    if runtime == .claude && !agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      values.append("claude-append-instructions-v1")
    }
    // Memory edits change prompt context without invalidating the native session.
    return fingerprint(values)
  }
  /// A queued message is addressed to the exact model and effort selected at enqueue time.
  static func dispatchKey(_ agent: Agent, directory: String, binary: String) -> String {
    key(agent, directory: directory, binary: binary, legacySelection: agent.modelSelection(for: agent.runtime))
  }

  /// Continuity survives a runtime switch but depends on instructions and directory.
  public static func continuityKey(_ agent: Agent, directory: String, binary: String,
    runtime: RuntimeKind? = nil, legacySelection: HarnessModelSelection? = nil) -> String {
    let runtime = runtime ?? agent.runtime
    let selection = legacySelection ?? (runtime == .agy ? agent.modelSelection(for: runtime) : .init())
    let values = [
      agent.id.uuidString, agent.name, agent.instructions, agent.domain, selection.model,
      selection.effort, agent.permissionMode, directory, binary,
    ]
    return fingerprint(values)
  }
  private static func fingerprint(_ values: [String]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: values)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func transcript(_ messages: [Message], body: (Message) -> String = { $0.text }) -> String {
    messages.filter { !$0.hidden }.map { message in
      let reaction = message.reaction.map { " 〔主人回应：\($0)〕" } ?? ""
      let state = message.run.map { " (" + $0.status.rawValue + ")" } ?? ""
      return
        "[\(message.sequence) \(message.senderName ?? message.role.rawValue)\(state)] \(body(message))\(reaction)"
    }.joined(separator: "\n")
  }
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
