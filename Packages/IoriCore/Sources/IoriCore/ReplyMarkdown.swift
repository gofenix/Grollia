import CryptoKit
import Foundation

/// Which links a reply is allowed to open.
///
/// Markdown parsing and rendering come from `swift-markdown` and `MarkdownView`.
/// This is the one policy that stays ours: a model can emit any `href`, and a
/// reply must not be able to launch a scheme this app has no business launching.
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
      if (scheme == "https" && parts?.port == 443) || (scheme == "http" && parts?.port == 80) {
        parts?.port = nil
      }
      if parts?.percentEncodedPath == "" { parts?.percentEncodedPath = "/" }
      // Preserve queries, fragments, case-sensitive paths and non-default
      // ports. They may be different resources, signed URLs, or page anchors.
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
    /// Every message is listed once, even with multiple equivalent URLs inside it.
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

    /// Upgrade only keys whose sources have been loaded. Other conversations
    /// retain their old keys until opened, and non-link favorites never change.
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

  /// On-device extraction for finished, visible messages. It does not resolve
  /// URLs, load previews, or treat links in code examples as web resources.
  public static func libraryLinks(in source: String, markdown: Bool) -> [LibraryLink] {
    guard source.range(of: "http", options: .caseInsensitive) != nil else { return [] }
    var links: [LibraryLink] = []
    var seen: Set<URL> = []
    func append(_ url: URL, label: String) {
      guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
        let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil,
        seen.insert(url).inserted
      else { return }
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
        // AttributedString can split a label around bold/emphasis. Rejoin its
        // contiguous runs before choosing the caption for that destination.
        if run.link != destination {
          if let destination { append(destination, label: label) }
          destination = run.link
          label = ""
        }
        if destination != nil { label += String(parsed[run.range].characters) }
      }
      if let destination { append(destination, label: label) }
    } else if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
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

  /// One line of plain prose for a roster preview.
  ///
  /// The roster shows the last message as a sentence, not as source: a reply
  /// that opens with `## 短答` or wraps a word in `**` would otherwise print its
  /// own markup in the sidebar. This drops the syntax and keeps the words. It is
  /// not a parser — the transcript renders the real Markdown — so it only has to
  /// be right about the shapes that appear at the start of a message.
  public static func preview(_ text: String, limit: Int = 200) -> String {
    // Code and tables are structure, not a sentence. A roster line made of
    // `fn load(id: &str) -> Result<Config, Error> {` says nothing a reader can
    // use, so both are dropped and the surrounding prose carries the preview.
    // Only a message that is nothing but code falls back to showing it.
    let prose = text.replacingOccurrences(
      of: #"(?s)```.*?(```|$)"#, with: " ", options: .regularExpression)
    let withoutTables = prose.replacingOccurrences(
      of: #"(?m)^\s*\|.*$"#, with: " ", options: .regularExpression)
    let body = withoutTables.trimmingCharacters(in: .whitespacesAndNewlines)
    var line = body.isEmpty ? text : withoutTables

    // A fenced block reads as its first line of code rather than as fences.
    if let fence = line.range(of: "```") {
      let after = line[fence.upperBound...]
      let code = after.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
      line = code.count > 1 ? String(code[1]) : ""
    }

    // Leading block syntax: heading marks, quote marks, list bullets, rules.
    line = line.replacingOccurrences(
      of: #"(?m)^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+|(-{3,}|_{3,}|\*{3,})\s*)"#,
      with: "", options: .regularExpression)

    // Images keep their alt text; links keep their label.
    line = line.replacingOccurrences(
      of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
    // Reference-style links and bare emphasis/code marks. A mark preceded by a
    // backslash is an escaped literal, so it is left for the unescape below.
    line = line.replacingOccurrences(
      of: #"(?<!\\)[*_~`]{1,3}"#, with: "", options: .regularExpression)
    // Table pipes and rules.
    line = line.replacingOccurrences(of: #"\s*\|\s*"#, with: " ", options: .regularExpression)
    // Escapes are syntax, not text.
    line = line.replacingOccurrences(of: #"\\([\\`*_{}\[\]()#+\-.!|>~])"#, with: "$1", options: .regularExpression)

    // An absolute path in the reader's home directory is mostly the same eleven
    // characters every time. A preview is one line wide, so the home prefix
    // becomes `~` and the rest of the line gets the space back.
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if !home.isEmpty, home != "/" {
      line = line.replacingOccurrences(of: home + "/", with: "~/")
      line = line.replacingOccurrences(of: home, with: "~")
    }

    let flattened = line
      .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard flattened.count > limit else { return flattened }
    return String(flattened.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
  }
}
