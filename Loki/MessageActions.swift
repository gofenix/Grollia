import AppKit
import LokiCore
import SwiftUI

struct MessageActions: View {
  let message: Message
  var retry: (() -> Void)?
  var reply: (() -> Void)?
  var copyText: String? = nil
  var react: ((String) -> Void)?

  @State private var copied = false

  var body: some View {
    HStack(spacing: 1) {
      if let reply {
        icon("arrowshape.turn.up.left", "回复这条消息") { reply() }
      }
      icon(copied ? "checkmark" : "square.on.square", copied ? "已复制" : "复制消息") {
        copy(copyText ?? message.text)
      }
      if let retry {
        icon("arrow.clockwise", "重新发送") { retry() }
      }
      if let react {
        Menu {
          Button("👍 赞") { react("👍") }
          Button("❤️ 喜爱") { react("❤️") }
          Button("🎉 庆祝") { react("🎉") }
        } label: {
          Image(systemName: "face.smiling").frame(width: 18, height: 16)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("添加回应").accessibilityLabel("添加回应").foregroundStyle(Theme.Palette.textSecondary)
      }
      more
    }
    .accessibilityElement(children: .contain)
  }

  private var more: some View {
    Menu {
      if let text = copyText ?? (message.text.isEmpty ? nil : message.text), !text.isEmpty {
        ShareLink(item: text) { Label("分享文本…", systemImage: "square.and.arrow.up") }
        Divider()
      }
      Button("复制消息 ID") { copy(message.id.uuidString) }
      if let run = message.run {
        Button("复制运行 ID") { copy(run.id.uuidString) }
        if let session = run.cliSessionID, !session.isEmpty {
          Button("复制 CLI 会话 ID") { copy(session) }
        }
      }
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 10.5, weight: .medium)).frame(width: 18, height: 16)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden).fixedSize().foregroundStyle(Theme.Palette.textSecondary).help("更多消息操作")
    .accessibilityLabel("更多消息操作")
  }

  private func icon(
    _ symbol: String, _ title: String, _ action: @escaping () -> Void
  ) -> some View {
    Button(action: action) { MessageActionGlyph(symbol: symbol, title: title) }
    .buttonStyle(.plain).help(title).accessibilityLabel(title)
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

private struct MessageActionGlyph: View {
  let symbol: String
  let title: String
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol).font(.system(size: 10.5, weight: .medium))
      .foregroundStyle(hovering ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
      .frame(width: 18, height: 16).contentShape(Rectangle())
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(0.1), value: hovering).accessibilityLabel(title)
  }
}
