import CryptoKit
import Darwin
import Foundation

public enum ReplyMarkdown {
  public static func isAllowedLink(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) else { return false }
    return scheme == "mailto" || url.host?.isEmpty == false
  }

  public struct LocalFileTarget: Equatable, Sendable {
    public let url: URL
    public let line: Int?
    public let endLine: Int?
    public let isImage: Bool

    public var displayLabel: String {
      guard let line else { return url.lastPathComponent }
      return "\(url.lastPathComponent):\(line)" + (endLine.map { "-\($0)" } ?? "")
    }
  }

  public static func localFileTarget(
    _ destination: String,
    workspaceRoot: String,
    allowedExtraRoots: [String] = []
  ) -> LocalFileTarget? {
    var path = destination
    var line: Int?
    var endLine: Int?
    if let suffix = path.firstMatch(of: /(?::([0-9]+)(?:-([0-9]+))?|#L([0-9]+)(?:-L([0-9]+))?)\z/) {
      guard let start = suffix.1 ?? suffix.3, let number = Int(start), number > 0 else { return nil }
      line = number
      if let end = suffix.2 ?? suffix.4 {
        guard let last = Int(end), last >= number else { return nil }
        endLine = last
      }
      path.removeSubrange(suffix.range)
    }
    if path.lowercased().hasPrefix("file://") {
      guard let parts = URLComponents(string: path),
        let host = parts.host, host.isEmpty || host.lowercased() == "localhost",
        parts.user == nil, parts.password == nil, parts.port == nil,
        parts.query == nil, parts.fragment == nil,
        let decoded = parts.percentEncodedPath.removingPercentEncoding else { return nil }
      path = decoded
    }

    func canonical(_ value: String) -> String? {
      guard value.hasPrefix("/"), !value.utf8.contains(0),
        let pointer = realpath(value, nil) else { return nil }
      defer { free(pointer) }
      return String(validatingCString: pointer)
    }
    func forbidden(_ value: String) -> Bool {
      value.split(separator: "/").contains {
        let name = $0.lowercased()
        return name == ".ssh" || name.hasSuffix(".app")
      }
    }

    let roots = [workspaceRoot, "/tmp", "/private/tmp", FileManager.default.temporaryDirectory.path]
      + allowedExtraRoots
    guard !forbidden(path), let resolved = canonical(path), !forbidden(resolved),
      resolved != canonical("/etc/passwd"),
      roots.contains(where: { root in
        guard let directory = canonical(root) else { return false }
        return resolved.utf8.starts(with: (directory == "/" ? "/" : directory + "/").utf8)
      }) else { return nil }
    var info = stat()
    guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    let url = URL(fileURLWithPath: resolved, isDirectory: false)
    let ext = url.pathExtension.lowercased()
    let isImage = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"].contains(ext)
    if !isImage && access(resolved, X_OK) == 0 {
      guard [
        "sh", "zsh", "bash", "py", "rb", "swift", "ts", "js", "md", "txt", "json", "yaml",
        "yml", "toml", "css", "html", "xml", "sql", "rs", "go", "c", "h", "cpp", "java", "kt",
      ].contains(ext) else { return nil }
    }
    return LocalFileTarget(url: url, line: line, endLine: endLine, isImage: isImage)
  }

  public struct LibraryLink: Equatable, Sendable {
    public let title: String
    public let url: URL
    // Favorite keys are opaque on disk, even for URLs with private query strings.
    public let addressKey: String
    public let destinationKey: String
    init(title: String, url: URL) {
      self.title = title
      self.url = url
      addressKey = Self.digest(url.absoluteString)
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let scheme = parts?.scheme?.lowercased()
      parts?.scheme = scheme
      let host = parts?.percentEncodedHost?.lowercased()
      parts?.percentEncodedHost = host
      if (scheme == "https" && parts?.port == 443) || (scheme == "http" && parts?.port == 80) { parts?.port = nil }
      if parts?.percentEncodedPath == "" { parts?.percentEncodedPath = "/" }
      // Queries, fragments, path case, and non-default ports can identify distinct links.
      let canonical = parts?.string ?? url.absoluteString
      destinationKey = canonical == url.absoluteString ? addressKey : Self.digest(canonical)
    }
    private static func digest(_ value: String) -> String {
      SHA256.hash(data: Data(value.utf8))
        .map { String(format: "%02x", $0) }.joined()
    }
  }

  public struct LibraryLinkSource: Equatable, Sendable {
    public let messageID: UUID
    public let date: Date
    public let link: LibraryLink
    public init(messageID: UUID, date: Date, link: LibraryLink) {
      self.messageID = messageID
      self.date = date
      self.link = link
    }
  }
  public struct LibraryLinkGroup: Equatable, Sendable {
    public let latest: LibraryLinkSource
    public let sources: [LibraryLinkSource]
    public let variants: [LibraryLink]
    public let legacyFavoriteIDs: Set<String>
    public var title: String {
      // A later pasted URL should not replace an article label with just its host.
      variants.first { $0.title != $0.url.host() }?.title ?? latest.link.title
    }
    public func favoriteID(in threadID: UUID) -> String {
      "link-destination:\(threadID):\(latest.link.destinationKey)"
    }
    /// Keep opaque keys for conversations that have yet to load.
    public func migrateFavorites(_ keys: inout Set<String>, in threadID: UUID) {
      guard !keys.isDisjoint(with: legacyFavoriteIDs) else { return }
      keys.subtract(legacyFavoriteIDs)
      keys.insert(favoriteID(in: threadID))
    }
    fileprivate init?(occurrences: [LibraryLinkSource]) {
      let ordered = occurrences.sorted { $0.date > $1.date }
      guard let latest = ordered.first else { return nil }
      self.latest = latest
      var seenIDs = Set<UUID>()
      sources = ordered.filter { seenIDs.insert($0.messageID).inserted }
      variants = ordered.map(\.link)
      legacyFavoriteIDs = Set(ordered.map { "link:\($0.messageID):\($0.link.addressKey)" })
    }
  }

  public static func groupedLibraryLinks(_ occurrences: [LibraryLinkSource]) -> [LibraryLinkGroup] {
    Dictionary(grouping: occurrences, by: { $0.link.destinationKey }).values
      .compactMap { LibraryLinkGroup(occurrences: $0) }
  }
  public static func libraryLinks(in source: String, markdown: Bool) -> [LibraryLink] {
    guard source.range(of: "http", options: .caseInsensitive) != nil else { return [] }
    var links: [LibraryLink] = []
    var seen: Set<URL> = []
    func append(_ url: URL, label: String) {
      guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
        let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil,
        seen.insert(url).inserted else { return }
      let caption = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      let title = caption.isEmpty || caption == url.absoluteString ? host : caption
      links.append(.init(title: String(title.prefix(160)), url: url))
    }
    if markdown {
      let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
      guard let parsed = try? AttributedString(markdown: source, options: options) else { return [] }
      var destination: URL?
      var label = ""
      for run in parsed.runs {
        // Rejoin link runs whose text was split by emphasis.
        if run.link != destination {
          if let destination { append(destination, label: label) }
          destination = run.link
          label = ""
        }
        if destination != nil { label += String(parsed[run.range].characters) }
      }
      if let destination { append(destination, label: label) }
    } else if let detector = linkDetector {
      let range = NSRange(source.startIndex..<source.endIndex, in: source)
      for match in detector.matches(in: source, range: range) {
        guard let url = match.url, let range = Range(match.range, in: source) else { continue }
        let caption = String(source[range])
        guard caption.lowercased().hasPrefix("http://") || caption.lowercased().hasPrefix("https://")
        else { continue }
        append(url, label: "")
      }
    }
    return links
  }

  private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
  private static let fencedCode = try! NSRegularExpression(pattern: #"(?s)```.*?(```|$)"#)
  private static let tables = try! NSRegularExpression(pattern: #"(?m)^\s*\|.*$"#)
  private static let blockSyntax = try! NSRegularExpression(
    pattern: #"(?m)^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+|(-{3,}|_{3,}|\*{3,})\s*)"#)
  private static let links = try! NSRegularExpression(pattern: #"!?\[([^\]]*)\]\([^)]*\)"#)
  private static let marks = try! NSRegularExpression(pattern: #"(?<!\\)[*_~`]{1,3}"#)
  private static let pipes = try! NSRegularExpression(pattern: #"\s*\|\s*"#)
  private static let escapes = try! NSRegularExpression(pattern: #"\\([\\`*_{}\[\]()#+\-.!|>~])"#)
  private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
  private static let home = FileManager.default.homeDirectoryForCurrentUser.path
  private static func replace(_ pattern: NSRegularExpression, in text: String, with value: String) -> String {
    pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count),
      withTemplate: value)
  }
  public static func preview(_ text: String, limit: Int = 200) -> String {
    let limit = max(0, limit)
    // Start with a bounded slice and fall back when it contains no prose.
    let budget = max(min(limit, Int.max / 4) * 4, 2048)
    var size = max(min(limit, Int.max / 4) * 3 / 2, 300)
    while let end = text.index(text.startIndex, offsetBy: size, limitedBy: text.endIndex),
      end != text.endIndex {
      let prefix = String(text[..<end])
      // Avoid treating a truncated link label/destination as literal prose.
      let safe = prefix.lastIndex(of: "[").flatMap { open in
        prefix[open...].contains(")") ? nil : String(prefix[..<open])
      } ?? prefix
      let plain = previewLine(safe, fallbackToCode: false)
      if plain.count > limit { return String(plain.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" }
      guard size < budget else { break }
      size = min(size <= Int.max / 2 ? size * 2 : budget, budget)
    }
    let plain = previewLine(text)
    guard plain.count > limit else { return plain }
    return String(plain.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
  }

  private static func previewLine(_ text: String, fallbackToCode: Bool = true) -> String {
    let hasCode = text.utf8.contains(96)
    let hasPipes = text.utf8.contains(124)
    var line = text
    if hasCode || hasPipes {
      let prose = hasCode ? replace(fencedCode, in: text, with: " ") : text
      let withoutTables = hasPipes ? replace(tables, in: prose, with: " ") : prose
      if !fallbackToCode || withoutTables.contains(where: { !$0.isWhitespace }) { line = withoutTables }
      // A fenced block reads as its first line of code rather than as fences.
      if hasCode, let fence = line.range(of: "```") {
        let after = line[fence.upperBound...]
        let code = after.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
        line = code.count > 1 ? String(code[1]) : ""
      }
    }
    line = replace(blockSyntax, in: line, with: "")
    if line.contains("[") { line = replace(links, in: line, with: "$1") }
    line = replace(marks, in: line, with: "")
    if line.contains("|") { line = replace(pipes, in: line, with: " ") }
    if line.contains("\\") { line = replace(escapes, in: line, with: "$1") }
    // Use the filename for a home-directory path so its prefix does not dominate the preview.
    if line.utf8.contains(47), !home.isEmpty, home != "/" {
      line = line.replacingOccurrences(of: home + "/", with: "~/")
      line = line.replacingOccurrences(of: home, with: "~")
    }
    return replace(whitespace, in: line, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public enum LocalReplyLink {
  public typealias Target = ReplyMarkdown.LocalFileTarget

  public static func encode(_ target: Target) -> String? {
    var parts = URLComponents()
    parts.scheme = "loki-file"
    parts.host = "open"
    var items = [URLQueryItem(name: "path", value: target.url.path)]
    if let line = target.line { items.append(.init(name: "line", value: String(line))) }
    if let end = target.endLine { items.append(.init(name: "endLine", value: String(end))) }
    parts.queryItems = items
    return parts.string
  }

  public static func resolve(_ url: URL, root: String) -> Target? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme == "loki-file", parts.host == "open", let items = parts.queryItems,
      let path = items.first?.value, path.hasPrefix("/") else { return nil }
    let line = items.first { $0.name == "line" }?.value
    let end = items.first { $0.name == "endLine" }?.value
    let destination = path + (line.map { ":" + $0 } ?? "") + (end.map { "-" + $0 } ?? "")
    guard let target = ReplyMarkdown.localFileTarget(destination, workspaceRoot: root),
      encode(target) == url.absoluteString else { return nil }
    return target
  }
}
