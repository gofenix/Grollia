/// Turns a selection from a message into the Markdown the composer holds.
///
/// The reader quotes a sentence or two, not a whole document: the whole selection
/// becomes one blockquote, each line prefixed with `>`, followed by the blank line
/// that keeps the writer's own sentence out of the quote.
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
}
