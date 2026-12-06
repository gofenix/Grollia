import Foundation

public enum CrossMention {
  /// Accept CJK/ASCII punctuation before global mentions.
  private static var tokenPattern: Regex<(Substring, Substring?, Substring?)> {
    /(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@\{([0-9a-fA-F-]+)\}|(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@([\p{L}\p{N}_-]+)/
  }
  public static func readableMention(_ agent: Agent, among agents: [Agent]) -> String {
    MentionAddress.readable(agent.id, name: agent.name, among: agents.map(\.name))
  }
  public static func readableGroupMention(_ room: ChatThread, among rooms: [ChatThread]) -> String {
    let title = room.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? "@群聊" : MentionAddress.readable(room.id, name: title, among: rooms.map(\.title))
  }
  public static func canonicalized(_ text: String, agents: [Agent], groups: [ChatThread] = []) -> String {
    let named = MentionAddress.canonicalized(text, candidates: agents.map { ($0.id, $0.name, $0.name.count) })
    return MentionAddress.canonicalized(named, candidates: groups.map {
      ($0.id, $0.title.trimmingCharacters(in: .whitespacesAndNewlines), $0.title.count)
    })
  }
  public static func parseAgents(in text: String, agents: [Agent], excluding excluded: UUID? = nil) -> [Agent] {
    resolve(text, candidates: agents, id: \.id, name: \.name) { $0.id != excluded }
  }
  public static func parseGroups(in text: String, rooms: [ChatThread]) -> [ChatThread] {
    resolve(text, candidates: rooms, id: \.id,
      name: { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }) { $0.kind == .group && !$0.archived }
  }
  private static func resolve<Candidate>(_ text: String, candidates: [Candidate], id: (Candidate) -> UUID,
    name: (Candidate) -> String, eligible: (Candidate) -> Bool) -> [Candidate] {
    let mentions = text.matches(of: tokenPattern)
    guard !mentions.isEmpty else { return [] }
    let byID = Dictionary(candidates.map { (id($0).uuidString.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    let byName = Dictionary(grouping: candidates) { name($0).lowercased() }
    var seen = Set<UUID>()
    return mentions.compactMap { match in
      let hit: Candidate?
      if let raw = match.output.1 { hit = byID[raw.lowercased()] }
      else {
        let named = byName[match.output.2?.lowercased() ?? ""]
        hit = named?.count == 1 ? named?.first : nil
      }
      guard let hit, eligible(hit), seen.insert(id(hit)).inserted else { return nil }
      return hit
    }
  }

  public static func handoffPrompt(
    task: String, fromBot: String, originTitle: String, excerpt: String = "") -> String {
    let taskLine = task.trimmingCharacters(in: .whitespacesAndNewlines)
    let body = taskLine.isEmpty ? "（主人点了你的名，但没写具体事。）" : taskLine
    let context = clippedExcerpt(excerpt)
    // Direct chat titles can duplicate the host name.
    let place: String = {
      let title = originTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      if title.isEmpty || title.caseInsensitiveCompare(fromBot) == .orderedSame { return "和 \(fromBot) 聊天时" }
      return "在「\(title)」里和 \(fromBot) 聊天时"
    }()
    var prompt = """
      主人\(place) @ 了你。你的回复会出现在这场对话里，像被拉进群一样直接说。

      要做的事：
      \(body)

      按这件事本身来做：该查就查、该改就改，用你自己的口吻简短说完。\
      旁白只是来处，不是另一份待办；不要再 @ 别人，也不要写交接协议。
      """
    if !context.isEmpty { prompt += "\n\n旁白：\(context)" }
    return prompt
  }
  public static func clippedExcerpt(_ excerpt: String, maxChars: Int = 180) -> String {
    let flat = excerpt
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .suffix(2)
      .joined(separator: " / ")
    guard !flat.isEmpty else { return "" }
    return flat.count <= maxChars ? flat : String(flat.prefix(maxChars - 1)) + "…"
  }
  public static func taskBody(from text: String) -> String {
    var result = text
    result = result.replacingOccurrences(
      of: #"(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@\{[0-9a-fA-F-]+\}"#, with: " ", options: .regularExpression)
    result = result.replacingOccurrences(
      of: #"(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@[\p{L}\p{N}_-]+"#, with: " ", options: .regularExpression)
    return result
      .split { $0.isWhitespace || "，、。；：！？".contains($0) }
      .joined(separator: " ")
  }
}

enum MentionAddress {
  static func exact(_ id: UUID) -> String { "@{\(id.uuidString.lowercased())}" }
  static func readable(_ id: UUID, name: String, among names: [String]) -> String {
    let key = name.lowercased()
    return names.lazy.filter { $0.lowercased() == key }.prefix(2).count > 1 ? exact(id) : "@" + name
  }
  static func counts(_ names: [String]) -> [String: Int] {
    names.reduce(into: [:]) { $0[$1.lowercased(), default: 0] += 1 }
  }
  static func canonicalized(_ text: String, candidates: [(id: UUID, name: String, length: Int)]) -> String {
    let counts = counts(candidates.map(\.name))
    var result = text
    // Longer names win when names share a prefix.
    for (id, name, _) in candidates.sorted(by: { $0.length > $1.length })
    where !name.isEmpty && counts[name.lowercased()] == 1 {
      let pattern = #"(?<![\p{L}\p{N}_-])@"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\p{L}\p{N}_-])"#
      result = result.replacingOccurrences(of: pattern, with: exact(id), options: [.regularExpression, .caseInsensitive])
    }
    return result
  }
}
