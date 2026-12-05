import IoriCore
import SwiftUI

/// A Bot's own settings, shown on the Activity page of its conversation.
/// Each row is a field or a switch that already does something; a row with
/// nowhere to go is not on this page.
struct BotSettingsPane: View {
  @Bindable var agent: Agent
  let thread: ChatThread
  let store: SessionStore
  let harnessBlock: String?
  @State private var showHarness = false
  @State private var showPermissions = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The page is split by what a setting reaches: this conversation or the
      // Bot. Each row carries its own one-line reason, as the settings pages of
      // chat apps do; nothing here is explained only on hover.
      section {
        Button { showHarness = true } label: {
          row("模型与运行时", detail: "这个 Bot 用哪个 CLI 和模型", value: harnessValue, chevron: true)
        }
        .buttonStyle(.plain)
        .disabled(harnessBlock != nil)
        .popover(isPresented: $showHarness, arrowEdge: .leading) {
          HarnessModelChooser(agent: agent, thread: thread, store: store)
        }
        if let harnessBlock {
          Text(harnessBlock)
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        Hairline()
        Button { showPermissions = true } label: {
          row("权限", detail: BotPermissionMode.resolve(agent.permissionMode).detail,
            value: BotPermissionMode.resolve(agent.permissionMode).label, chevron: true)
        }
        .buttonStyle(.plain)
        .disabled(thread.archived)
        .popover(isPresented: $showPermissions, arrowEdge: .leading) {
          permissionChooser
        }
      }
      section("这个 Bot") {
        fieldRow("一句话描述", detail: "它负责什么，一句话", text: $agent.about, placeholder: "例如：帮我盯发布")
        Hairline()
        fieldRow("默认工作目录", detail: "新会话从这里开始", text: $agent.defaultWorkdir, placeholder: "绝对路径")
          .help("已打开的会话有自己的工作目录，在「活动 → 这台 Mac」里改。")
        Hairline()
        pickerRow("主动开口", detail: "对话安静够久时自己找话说", selection: $agent.proactiveMinutes) {
          Text("从不").tag(0)
          Text("安静 15 分钟").tag(15)
          Text("安静 1 小时").tag(60)
          Text("安静 1 天").tag(1440)
        }
        .help("自己开口的消息会标成「自己说的」。")
      }
    }
    .onChange(of: agent.defaultWorkdir) { _, _ in store.save() }
    .onChange(of: agent.proactiveMinutes) { _, _ in store.save() }
    .onChange(of: agent.about) { _, _ in store.save() }
  }

  private var permissionChooser: some View {
    let current = BotPermissionMode.resolve(agent.permissionMode)
    let rowShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    return VStack(alignment: .leading, spacing: 0) {
      Text("权限")
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Theme.Palette.textTertiary)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
      ForEach(BotPermissionMode.allCases, id: \.rawValue) { mode in
        Button {
          agent.permissionMode = mode.rawValue
          store.save()
          showPermissions = false
        } label: {
          HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text(mode.label)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Theme.Palette.textPrimary)
              Text(mode.detail)
                .font(Theme.Typography.micro)
                .foregroundStyle(Theme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if current == mode {
              Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, 2)
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            current == mode ? Theme.Palette.menuSelection.opacity(0.92) : Color.clear,
            in: rowShape)
          .contentShape(rowShape)
        }
        .buttonStyle(.plain)
      }
      if agent.runtime == .codex {
        Text("Codex 只区分「跳过」与「询问」：跳过审批 / 拒绝需审批 → never；其余 → on-request。")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 12)
          .padding(.top, 6)
          .padding(.bottom, 4)
      } else if agent.runtime != .claude {
        Text("当前运行时不会读取此设置。")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 12)
          .padding(.top, 6)
          .padding(.bottom, 4)
      }
    }
    .padding(.horizontal, 4)
    .padding(.bottom, 4)
    .frame(width: 288, alignment: .leading)
    .background {
      // Opaque plate above the material: without it light text behind bleeds
      // through in dark mode.
      ZStack {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.Palette.surfaceRaised)
      }
    }
  }

  private var harnessValue: String {
    let model = agent.model.isEmpty ? "CLI 默认" : agent.model
    return "\(agent.runtime.chooserLabel) · \(model)"
  }

  /// A titled group of rows on the page itself, with no plate around it. The
  /// rows are told apart by hairlines and the title sits above them in small
  /// grey type, the way chat apps lay out a conversation's settings.
  private func section<Content: View>(_ title: String? = nil, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      if let title {
        Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
          .padding(.top, 4)
      }
      VStack(alignment: .leading, spacing: 0) { content() }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.vertical, 10)
  }

  private func row(_ title: String, detail: String? = nil, value: String, chevron: Bool) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        if let detail {
          Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .lineLimit(2)
        }
      }
      Spacer(minLength: 8)
      Text(value).font(Theme.Typography.meta).foregroundStyle(.secondary).lineLimit(1)
        .fixedSize()
      if chevron {
        Image(systemName: "chevron.right").font(Theme.Typography.micro).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 7)
    .contentShape(Rectangle())
  }

  private func toggle(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        if let detail {
          Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).disabled(thread.archived)
    }
    .padding(.vertical, 7)
    .contentShape(Rectangle())
  }

  /// One line, title and reason on the left and the field on the right, so a
  /// field reads like the rows around it instead of a form block.
  private func fieldRow(_ title: String, detail: String? = nil, text: Binding<String>, placeholder: String) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        if let detail {
          Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      TextField(placeholder, text: text)
        .textFieldStyle(.plain)
        .font(Theme.Typography.meta)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 190)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .disabled(thread.archived)
    }
    .padding(.vertical, 7)
    .contentShape(Rectangle())
  }

  /// A row whose control is a menu of a few choices.
  private func pickerRow<Content: View>(_ title: String, detail: String? = nil, selection: Binding<Int>,
    @ViewBuilder content: () -> Content) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        if let detail {
          Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      Picker(title, selection: selection) { content() }
        .labelsHidden()
        .fixedSize()
        .disabled(thread.archived)
    }
    .padding(.vertical, 7)
    .contentShape(Rectangle())
  }
}
