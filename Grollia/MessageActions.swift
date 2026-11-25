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
  /// Points the composer at this message so the next turn answers it.
  var reply: (() -> Void)?
  /// Overrides `message.text` when copying (e.g. a task card whose final answer moved).
  var copyText: String? = nil
  var react: ((String) -> Void)?

  @State private var copied = false

  var body: some View {
    HStack(spacing: 1) {
      if let reply {
        icon("arrowshape.turn.up.left", "Reply to this message") { reply() }
      }
      icon(copied ? "checkmark" : "square.on.square", copied ? "Copied" : "Copy message") {
        copy(copyText ?? message.text)
      }
      if let retry {
        icon("arrow.clockwise", "Run this prompt again") { retry() }
      }
      if let react {
        Menu {
          Button("👍 Like") { react("👍") }
          Button("❤️ Love") { react("❤️") }
          Button("🎉 Celebrate") { react("🎉") }
        } label: {
          Image(systemName: "face.smiling").frame(width: 18, height: 16)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("React to message").accessibilityLabel("React to message")
        .foregroundStyle(Theme.Palette.textSecondary)
      }
      more
    }
    .accessibilityElement(children: .contain)
  }

  private var more: some View {
    Menu {
      if let text = copyText ?? (message.text.isEmpty ? nil : message.text), !text.isEmpty {
        ShareLink(item: text) { Label("Share text…", systemImage: "square.and.arrow.up") }
        Divider()
      }
      Button("Copy message ID") { copy(message.id.uuidString) }
      if let run = message.run {
        Button("Copy run ID") { copy(run.id.uuidString) }
        if let session = run.cliSessionID, !session.isEmpty {
          Button("Copy CLI session ID") { copy(session) }
        }
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10.5, weight: .medium))
        .frame(width: 18, height: 16)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .foregroundStyle(Theme.Palette.textSecondary)
    .help("More message actions")
    .accessibilityLabel("More message actions")
  }

  private func icon(
    _ symbol: String, _ title: String, _ action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      MessageActionGlyph(symbol: symbol, title: title)
    }
    .buttonStyle(.plain)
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

/// One glyph in the hover bar. It brightens under the pointer and never draws a
/// background of its own, so the bar stays three muted marks.
private struct MessageActionGlyph: View {
  let symbol: String
  let title: String
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 10.5, weight: .medium))
      .foregroundStyle(hovering ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
      .frame(width: 18, height: 16)
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(0.1), value: hovering)
      .accessibilityLabel(title)
  }
}
