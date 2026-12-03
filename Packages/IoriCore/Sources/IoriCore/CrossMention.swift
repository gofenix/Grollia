import Foundation

/// Global `@` addressing for direct chats: other Bots and group threads, not
/// just members of the current room.
public enum CrossMention {
  /// Same token shape the room selector uses: `@{uuid}` or `@Name`.
  /// Leading whitespace or CJK/ASCII punctuation, so `，@Scout` still counts.
  private static var tokenPattern: Regex<(Substring, Substring?, Substring?)> {
    /(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@\{([0-9a-fA-F-]+)\}|(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@([\p{L}\p{N}_-]+)/
  }

  public static func readableMention(_ agent: Agent, among agents: [Agent]) -> String {
    let shared = agents.filter {
      $0.name.lowercased() == agent.name.lowercased()
    }.count
    return shared > 1 ? RoomPolicy.mention(agent) : "@" + agent.name
  }

  public static func readableGroupMention(_ room: ChatThread, among rooms: [ChatThread]) -> String {
    let title = room.title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return "@群聊" }
    let shared = rooms.filter {
      $0.title.lowercased() == title.lowercased()
    }.count
    return shared > 1 ? "@{\(room.id.uuidString.lowercased())}" : "@" + title
  }

  /// Turns unique `@Name` tokens into `@{uuid}` so parsing is exact.
  public static func canonicalized(
    _ text: String, agents: [Agent], groups: [ChatThread] = []
  ) -> String {
    var result = text
    let agentCounts = agents.reduce(into: [String: Int]()) {
      $0[$1.name.lowercased(), default: 0] += 1
    }
    for agent in agents.sorted(by: { $0.name.count > $1.name.count })
    where agentCounts[agent.name.lowercased()] == 1 && !agent.name.isEmpty {
      let pattern =
        "(?<![\\p{L}\\p{N}_-])@" + NSRegularExpression.escapedPattern(for: agent.name)
        + "(?![\\p{L}\\p{N}_-])"
      result = result.replacingOccurrences(
        of: pattern, with: RoomPolicy.mention(agent),
        options: [.regularExpression, .caseInsensitive])
    }
    let groupCounts = groups.reduce(into: [String: Int]()) {
      let title = $1.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty else { return }
      $0[title.lowercased(), default: 0] += 1
    }
    for room in groups.sorted(by: { $0.title.count > $1.title.count }) {
      let title = room.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty, groupCounts[title.lowercased()] == 1 else { continue }
      let pattern =
        "(?<![\\p{L}\\p{N}_-])@" + NSRegularExpression.escapedPattern(for: title)
        + "(?![\\p{L}\\p{N}_-])"
      result = result.replacingOccurrences(
        of: pattern, with: "@{\(room.id.uuidString.lowercased())}",
        options: [.regularExpression, .caseInsensitive])
    }
    return result
  }

  public static func parseAgents(
    in text: String, agents: [Agent], excluding excluded: UUID? = nil
  ) -> [Agent] {
    let names = agents.map { $0.name.lowercased() }
    let mentions = text.matches(of: tokenPattern)
    guard !mentions.isEmpty else { return [] }
    var seen = Set<UUID>()
    var found: [Agent] = []
    for match in mentions {
      let hit: Agent?
      if let id = match.output.1 {
        hit = agents.first { $0.id.uuidString.lowercased() == id.lowercased() }
      } else {
        let name = String(match.output.2 ?? "").lowercased()
        guard names.filter({ $0 == name }).count == 1 else { continue }
        hit = agents.first { $0.name.lowercased() == name }
      }
      guard let agent = hit, agent.id != excluded, seen.insert(agent.id).inserted else { continue }
      found.append(agent)
    }
    return found
  }

  public static func parseGroups(in text: String, rooms: [ChatThread]) -> [ChatThread] {
    let titles = rooms.map {
      $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    let mentions = text.matches(of: tokenPattern)
    guard !mentions.isEmpty else { return [] }
    var seen = Set<UUID>()
    var found: [ChatThread] = []
    for match in mentions {
      let hit: ChatThread?
      if let id = match.output.1 {
        hit = rooms.first { $0.id.uuidString.lowercased() == id.lowercased() }
      } else {
        let name = String(match.output.2 ?? "").lowercased()
        guard titles.filter({ $0 == name }).count == 1 else { continue }
        hit = rooms.first {
          $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
        }
      }
      guard let room = hit, room.kind == .group, !room.archived,
        seen.insert(room.id).inserted
      else { continue }
      found.append(room)
    }
    return found
  }

  /// Prompt for an `@Other` guest turn that answers in the origin chat.
  ///
  /// The ask after `@` is the job — tools and workers are fine when it needs
  /// them. What we avoid is dumping the other chat so the target restarts that
  /// unrelated work instead of the line the owner actually wrote.
  public static func handoffPrompt(
    task: String, fromBot: String, originTitle: String, excerpt: String = ""
  ) -> String {
    let taskLine = task.trimmingCharacters(in: .whitespacesAndNewlines)
    let body = taskLine.isEmpty ? "（主人点了你的名，但没写具体事。）" : taskLine
    let context = clippedExcerpt(excerpt)
    // Direct-chat titles often equal the host bot name ("Claude"); don't say
    // 「Claude」和「Claude」.
    let place: String = {
      let title = originTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      if title.isEmpty || title.caseInsensitiveCompare(fromBot) == .orderedSame {
        return "和 \(fromBot) 聊天时"
      }
      return "在「\(title)」里和 \(fromBot) 聊天时"
    }()
    var prompt = """
      主人\(place) @ 了你。你的回复会出现在这场对话里，像被拉进群一样直接说。

      要做的事：
      \(body)

      按这件事本身来做：该查就查、该改就改，用你自己的口吻简短说完。\
      旁白只是来处，不是另一份待办；不要再 @ 别人，也不要写交接协议。
      """
    if !context.isEmpty {
      prompt += "\n\n旁白：\(context)"
    }
    return prompt
  }

  /// At most two short lines — enough for tone, not enough to restart a job.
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

  /// Strip @ tokens so the target sees the ask, not the addressing.
  public static func taskBody(from text: String) -> String {
    var result = text
    result = result.replacingOccurrences(
      of: #"(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@\{[0-9a-fA-F-]+\}"#,
      with: " ", options: .regularExpression)
    result = result.replacingOccurrences(
      of: #"(?:^|[\s，、。；：！？,.!?;:（）()\[\]"'“”‘’])@[\p{L}\p{N}_-]+"#,
      with: " ", options: .regularExpression)
    return result
      .split { $0.isWhitespace || "，、。；：！？".contains($0) }
      .joined(separator: " ")
  }
}
