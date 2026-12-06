public enum QuotedText {
  public static func blockquote(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let quoted = trimmed
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { "> \($0)" }
      .joined(separator: "\n")
    return quoted + "\n\n"
  }
  /// Return a leading Markdown quote separately from the message that follows.
  public static func splitLeadingQuote(_ text: String) -> (quote: String?, body: String) {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    var index = 0
    while index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
    var quoteLines: [String] = []
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix(">") {
        var content = String(trimmed.dropFirst())
        if content.hasPrefix(" ") { content.removeFirst() }
        quoteLines.append(content)
        index += 1
      } else { break }
    }
    guard !quoteLines.isEmpty else { return (nil, text) }
    while index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
    let quote = quoteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let body = lines[index...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !quote.isEmpty else { return (nil, body.isEmpty ? text : body) }
    return (quote, body)
  }
}
