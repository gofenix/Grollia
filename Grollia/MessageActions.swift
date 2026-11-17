import AppKit
import GrolliaCore
import SwiftUI

/// The actions every message carries on hover: copy it, run its prompt again, and
/// reach the identifiers behind the turn.
///
/// The bar keeps its width in the layout while it is invisible, so hovering a
/// message never moves the text under the pointer. It holds no background of its
/// own: three muted glyphs read as an affordance, a chip would read as a control
/// the reply is competing with.
struct MessageActions: View {
  let message: Message
  /// Present only when re-sending this message's prompt makes sense: the reply
  /// failed, it was stopped, or it is the newest one in the conversation.
  var retry: (() -> Void)?

  @State private var copied = false

  var body: some View {
    HStack(spacing: 1) {
      icon(copied ? "checkmark" : "square.on.square", copied ? "Copied" : "Copy message") {
        copy(message.text)
      }
      if let retry {
        icon("arrow.clockwise", "Run this prompt again") { retry() }
      }
      more
    }
    .accessibilityElement(children: .contain)
  }

  private var more: some View {
    Menu {
      Button("Copy message ID") { copy(message.id.uuidString) }
      if let run = message.run {
        Button("Copy run ID") { copy(run.id.uuidString) }
        if let session = run.cliSessionID, !session.isEmpty {
          Button("Copy CLI session ID") { copy(session) }
        }
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10, weight: .medium))
        .frame(width: 18, height: 16)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .foregroundStyle(.secondary)
    .help("Message identifiers")
    .accessibilityLabel("Message identifiers")
  }

  private func icon(
    _ symbol: String, _ title: String, _ action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .medium))
        .frame(width: 18, height: 16)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .help(title)
    .accessibilityLabel(title)
  }

  private func copy(_ text: String) {
    guard !text.isEmpty else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    copied = true
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.2))
      copied = false
    }
  }
}
