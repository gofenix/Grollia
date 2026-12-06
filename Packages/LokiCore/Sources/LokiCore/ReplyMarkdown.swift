import CryptoKit
import Foundation

public enum ReplyMarkdown {
  public static func isAllowedLink(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) else { return false }
    return scheme == "mailto" || url.host?.isEmpty == false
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
