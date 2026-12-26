import AppKit
import LokiCore
import SwiftUI

struct MessageActions: View {
  let message: WorkspaceMessage
  let showTime: Bool
  var retry: (() -> Void)?
  var reply: (() -> Void)?
  var copyText: String? = nil
  var react: ((String) -> Void)?

  @State private var copied = false
  @State private var copyRevision = 0

  var body: some View {
    HStack(spacing: 2) {
      if showTime && message.role != .user { timestamp }
      if let reply {
        icon("arrowshape.turn.up.left", "回复这条消息") { reply() }
      }
      icon(copied ? "checkmark" : "square.on.square", copied ? "已复制" : "复制消息", highlighted: copied) {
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
          Button("😂 大笑") { react("😂") }
          Button("🔥 火热") { react("🔥") }
        } label: {
          MessageActionGlyph(symbol: "face.smiling")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("添加回应").accessibilityLabel("添加回应")
      }
      more
      if showTime && message.role == .user { timestamp }
    }
    .accessibilityElement(children: .contain)
    .task(id: copyRevision) {
      guard copied else { return }
      do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
      copied = false
    }
  }

  private var timestamp: some View {
    Text(message.createdAt.formatted(date: .omitted, time: .shortened))
      .font(Theme.Typography.micro).monospacedDigit().foregroundStyle(Theme.Palette.textTertiary)
      .fixedSize().padding(.horizontal, 5)
      .accessibilityLabel("发送于 \(message.createdAt.formatted(date: .abbreviated, time: .shortened))")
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
      MessageActionGlyph(symbol: "ellipsis")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden).fixedSize().help("更多消息操作")
    .accessibilityLabel("更多消息操作")
  }

  private func icon(
    _ symbol: String, _ title: String, highlighted: Bool = false, _ action: @escaping () -> Void
  ) -> some View {
    Button(action: action) { MessageActionGlyph(symbol: symbol, highlighted: highlighted) }
    .buttonStyle(QuietHoverStyle()).help(title).accessibilityLabel(title)
  }

  private func copy(_ text: String) {
    guard !text.isEmpty else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    Theme.Haptics.tap()
    copied = true
    copyRevision &+= 1
  }
}

private struct MessageActionGlyph: View {
  let symbol: String
  var highlighted = false
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol).font(.system(size: 11, weight: .medium))
      .foregroundStyle(highlighted || hovering ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
      .contentTransition(.symbolEffect(.replace))
      .frame(width: 24, height: 24)
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(0.1), value: hovering)
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: highlighted)
  }
}
