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
