import Foundation
import Synchronization

public struct WorkspaceFileEntry: Identifiable, Equatable, Sendable, Hashable {
  public let id: String
  public let relativePath: String
  public let name: String
  public let parentPath: String
  public let isDirectory: Bool

  public init(relativePath: String, name: String, parentPath: String, isDirectory: Bool) {
    id = relativePath
    self.relativePath = relativePath
    self.name = name
    self.parentPath = parentPath
    self.isDirectory = isDirectory
  }
}

public actor WorkspaceFileIndex {
  private static let skipped: Set<String> = [
    ".git", ".build", "node_modules", "DerivedData", ".swiftpm", "Pods", ".DS_Store",
  ]
  private let ttl: Duration
  private let maxEntries: Int
  private var cache: [String: (expires: ContinuousClock.Instant, entries: [WorkspaceFileEntry])] = [:]

  public init(ttl: Duration = .seconds(15), maxEntries: Int = 3_000) {
    self.ttl = ttl
    self.maxEntries = maxEntries
  }

  public func invalidate(directory: String? = nil) {
    if let directory { cache.removeValue(forKey: Self.normalized(directory)) }
    else { cache.removeAll() }
  }

  private static func normalized(_ path: String) -> String {
    URL(filePath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
  }

  public func files(in directory: String, query: String, limit: Int = 30) async -> [WorkspaceFileEntry] {
    guard !directory.isEmpty, maxEntries > 0, limit > 0 else { return [] }
    let path = Self.normalized(directory)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
      cache.removeValue(forKey: path)
      return []
    }
    cache = cache.filter { $0.value.expires > .now }
    let entries: [WorkspaceFileEntry]
    if let cached = cache[path] {
      entries = cached.entries
    } else {
      entries = scan(path)
      if Task.isCancelled { return [] }
      cache[path] = (.now.advanced(by: ttl), entries)
    }
    let needle = query.lowercased()
    if needle.isEmpty { return Array(entries.prefix(limit)) }
    let matches = entries.compactMap { entry -> (entry: WorkspaceFileEntry, rank: Int, length: Int)? in
      guard let rank = Self.rank(entry, needle) else { return nil }
      return (entry, rank, entry.relativePath.count)
    }
    return matches.sorted {
      if $0.rank != $1.rank { return $0.rank < $1.rank }
      if $0.length != $1.length { return $0.length < $1.length }
      return $0.entry.relativePath.localizedStandardCompare($1.entry.relativePath) == .orderedAscending
    }.prefix(limit).map(\.entry)
  }

  // Visit one level at a time so a large subtree cannot hide the rest of the root.
  private func scan(_ path: String) -> [WorkspaceFileEntry] {
    var parents = [""]
    var entries: [WorkspaceFileEntry] = []
    let root = URL(filePath: path, directoryHint: .isDirectory)
    while !parents.isEmpty && entries.count < maxEntries && !Task.isCancelled {
      var level: [WorkspaceFileEntry] = []
      for parent in parents {
        guard let children = FileManager.default.enumerator(at: root.appending(path: parent),
          includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsSubdirectoryDescendants])
        else { continue }
        for case let child as URL in children {
          let name = child.lastPathComponent
          guard !Self.skipped.contains(name) else { continue }
          let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
          let relative = parent.isEmpty ? name : parent + "/" + name
          level.append(WorkspaceFileEntry(relativePath: relative, name: name, parentPath: parent,
            isDirectory: values?.isDirectory == true && values?.isSymbolicLink != true))
          if level.count + entries.count >= maxEntries || Task.isCancelled { break }
        }
        if level.count + entries.count >= maxEntries || Task.isCancelled { break }
      }
      level.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
      entries += level
      parents = level.filter(\.isDirectory).map(\.relativePath)
    }
    return entries
  }

  private static func rank(_ entry: WorkspaceFileEntry, _ query: String) -> Int? {
    let name = entry.name.lowercased()
    if name == query { return 0 }
    if name.hasPrefix(query) { return 1 }
    let path = entry.relativePath.lowercased()
    if path.hasPrefix(query) || "-_/.".contains(where: { path.contains(String($0) + query) }) { return 2 }
    if path.contains(query) { return 3 }
    var remaining = path[...]
    for character in query {
      guard let index = remaining.firstIndex(of: character) else { return nil }
      remaining = remaining[remaining.index(after: index)...]
    }
    return 4
  }
}

public struct ComposerSkillItem: Identifiable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let description: String
  public let source: String
  public let instruction: String?
  public let filePath: String?

  public init(id: String, name: String, description: String, source: String,
    instruction: String? = nil, filePath: String? = nil) {
    self.id = id
    self.name = name
    self.description = description
    self.source = source
    self.instruction = instruction
    self.filePath = filePath
  }
}

public enum ComposerMentionFormatting {
  public static func formatPath(_ relativePath: String) -> String {
    let path = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard path.contains(where: { $0.isWhitespace || $0 == "\"" }) else { return "@" + path }
    return "@\"" + path.replacingOccurrences(of: "\"", with: "") + "\""
  }

  public static func formatFolder(_ relativePath: String) -> String {
    let path = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
    return formatPath(path.isEmpty || path.hasSuffix("/") ? path : path + "/")
  }
}

public enum ComposerPromptResolver {
  public static func invokedSkillNames(in text: String) -> [String] {
    guard let tokens = try? NSRegularExpression(pattern: #"(?<!\S)\$([\p{L}\p{N}_-]+)"#) else { return [] }
    var seen = Set<String>()
    return tokens.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
      guard let range = Range(match.range(at: 1), in: text) else { return nil }
      let name = String(text[range])
      guard name.contains(where: \.isLetter), seen.insert(name.lowercased()).inserted else { return nil }
      return name
    }
  }

  public static func resolveSkillsBlock(in text: String, available: [ComposerSkillItem],
    maxChars: Int = 8000) -> String? {
    var block = "<invoked_skills>\n"
    let end = "\n</invoked_skills>"
    guard maxChars > block.count + end.count else { return nil }
    var matched = false
    for name in invokedSkillNames(in: text) {
      guard let skill = available.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        continue
      }
      let source = [skill.source, skill.filePath].compactMap { $0 }.joined(separator: " · ")
      let entry = (matched ? "\n\n" : "") + "$\(skill.name) (\(source))\n" + (skill.instruction ?? skill.description)
      let remaining = maxChars - block.count - end.count
      guard remaining > 0 else { break }
      matched = true
      if entry.count > remaining {
        block += entry.prefix(remaining - 1) + "…"
        break
      }
      block += entry
    }
    return matched ? block + end : nil
  }
}

public enum ComposerSkillCatalog {
  private struct CacheKey: Hashable, Sendable {
    let workingDirectory: String
    let homeDirectory: String
  }
  private struct CacheEntry: Sendable {
    let expires: ContinuousClock.Instant
    let items: [ComposerSkillItem]
  }
  private static let cacheTTL: Duration = .seconds(15)
  private static let cache = Mutex<[CacheKey: CacheEntry]>([:])

  public static func invalidateCache() {
    cache.withLock { $0.removeAll() }
  }

  public static func localSkills(workingDirectory: String,
    homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [ComposerSkillItem] {
    let key = CacheKey(workingDirectory: workingDirectory, homeDirectory: homeDirectory)
    let now = ContinuousClock.now
    if let hit = cache.withLock({ $0[key] }), hit.expires > now {
      return hit.items
    }
    let locations = [
      (workingDirectory, ".claude", "workspace"), (workingDirectory, ".agents", "workspace"),
      (homeDirectory, ".claude", "claude"), (homeDirectory, ".codex", "codex"),
      (homeDirectory, ".agents", "agents"),
    ]
    var local: [ComposerSkillItem] = []
    for (base, folder, source) in locations where !base.isEmpty {
      let root = URL(filePath: base).appending(path: folder + "/skills")
      var level = [root]
      for depth in 0...2 {
        var next: [URL] = []
        for directory in level {
          let file = directory.appending(path: "SKILL.md")
          if let text = try? String(contentsOf: file, encoding: .utf8) {
            local.append(skill(text, file: file, source: source))
          }
          guard depth < 2, let children = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
          // Skill managers often install symlinks into a shared library.
          next += children.filter { child in
            var isDirectory: ObjCBool = false
            return child.hasDirectoryPath ||
              (FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory) && isDirectory.boolValue)
          }.sorted { $0.path < $1.path }
        }
        level = next
      }
    }
    let result = merged(local: local, knowledge: [])
    cache.withLock {
      if $0.count >= 32 { $0.removeAll(keepingCapacity: true) }
      $0[key] = CacheEntry(expires: now.advanced(by: cacheTTL), items: result)
    }
    return result
  }

  public static func merged(local: [ComposerSkillItem], knowledge: [ComposerSkillItem]) -> [ComposerSkillItem] {
    var names: Set<String> = []
    return (local + knowledge).filter { names.insert($0.name.lowercased()).inserted }
  }

  private static func skill(_ text: String, file: URL, source: String) -> ComposerSkillItem {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    func clean(_ line: String) -> String { line.trimmingCharacters(in: .whitespacesAndNewlines) }
    var fields: [String: String] = [:]
    var start = 0
    if lines.first.map(clean) == "---", let end = lines.indices.dropFirst().first(where: { clean(lines[$0]) == "---" }) {
      start = end + 1
      for i in 1..<end {
        guard !lines[i].hasPrefix(" "), let colon = lines[i].firstIndex(of: ":") else { continue }
        let key = clean(String(lines[i][..<colon]))
        guard key == "name" || key == "description" else { continue }
        var value = clean(String(lines[i][lines[i].index(after: colon)...]))
        if value.hasPrefix(">") || value.hasPrefix("|") {
          let block = lines[(i + 1)..<end].prefix { $0.isEmpty || $0.first?.isWhitespace == true }
          value = block.map(clean).joined(separator: value.hasPrefix(">") ? " " : "\n")
        } else if value.count >= 2, let quote = value.first, quote == value.last, quote == "'" || quote == "\"" {
          value = String(value.dropFirst().dropLast())
        }
        if !clean(value).isEmpty { fields[key] = clean(value) }
      }
    }
    let body = clean(lines[start...].joined(separator: "\n"))
    let first = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let description = fields["description"] ?? clean(String(first.drop(while: { $0 == "#" })))
    return ComposerSkillItem(id: file.path, name: fields["name"] ?? file.deletingLastPathComponent().lastPathComponent,
      description: description, source: source, instruction: body.isEmpty ? nil : body, filePath: file.path)
  }
}

public enum ComposerTriggerKind: Equatable, Sendable { case mention, skill, slash }

public struct ComposerTriggerMatch: Equatable, Sendable {
  public let kind: ComposerTriggerKind
  public let query: String
  public let utf16Range: NSRange
  public let replacementRange: Range<String.Index>

  public init(kind: ComposerTriggerKind, query: String, utf16Range: NSRange, replacementRange: Range<String.Index>) {
    self.kind = kind
    self.query = query
    self.utf16Range = utf16Range
    self.replacementRange = replacementRange
  }
}

public enum ComposerTriggerParser {
  public static func parse(text: String, cursorUTF16: Int) -> ComposerTriggerMatch? {
    let offset = min(max(0, cursorUTF16), text.utf16.count)
    let raw = String.Index(utf16Offset: offset, in: text)
    // A selection can bisect a surrogate pair or an extended grapheme cluster.
    let end = raw.samePosition(in: text) ?? text.indices.last(where: { $0 < raw }) ?? text.startIndex
    var start = end
    while start > text.startIndex {
      let previous = text.index(before: start)
      if text[previous].isWhitespace { break }
      start = previous
    }
    guard start < end else { return nil }
    let query = String(text[text.index(after: start)..<end])
    let kind: ComposerTriggerKind
    switch text[start] {
    case "@": kind = .mention
    case "$": kind = .skill
    case "/" where !query.contains("/"): kind = .slash
    default: return nil
    }
    let range = start..<end
    return ComposerTriggerMatch(kind: kind, query: query, utf16Range: NSRange(range, in: text), replacementRange: range)
  }
}
