import LokiCore
import SwiftUI

struct BotSettingsPane: View {
  @Bindable var agent: Agent
  let thread: ChatThread
  let store: SessionStore
  let harnessBlock: String?
  @State private var showHarness = false
  @State private var showPermissions = false
  @State private var aboutDraft: String?
  @State private var workdirDraft: String?
  @FocusState private var focusedField: Field?
  private enum Field: Hashable { case about, workdir }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      section {
        Button { showHarness = true } label: {
          row("模型与运行时", detail: "这个 Bot 用哪个 CLI 和模型", value: harnessValue)
        }
        .buttonStyle(.plain).disabled(harnessBlock != nil)
        .popover(isPresented: $showHarness, arrowEdge: .leading) {
          HarnessModelChooser(agent: agent, thread: thread, store: store)
        }
        if let harnessBlock {
          Text(harnessBlock).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
            .padding(.horizontal, 8).padding(.bottom, 6)
        }
        Hairline()
        Button { showPermissions = true } label: {
          row("权限", detail: BotPermissionMode.resolve(agent.permissionMode).detail,
            value: BotPermissionMode.resolve(agent.permissionMode).label)
        }
        .buttonStyle(.plain).disabled(thread.archived)
        .popover(isPresented: $showPermissions, arrowEdge: .leading) { permissionChooser }
      }
      section("这个 Bot") {
        fieldRow("一句话描述", detail: "它负责什么，一句话", placeholder: "例如：帮我盯发布", field: .about)
        Hairline()
        fieldRow("默认工作目录", detail: "新会话从这里开始", placeholder: "绝对路径", field: .workdir)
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
    .onChange(of: focusedField) { old, _ in if let old { commit(old) } }
    .onChange(of: agent.proactiveMinutes) { _, _ in store.save() }
    .onDisappear { commit(.about); commit(.workdir) }
  }

  private func draft(_ field: Field) -> Binding<String> {
    Binding(
      get: { field == .about ? (aboutDraft ?? agent.about) : (workdirDraft ?? agent.defaultWorkdir) },
      set: { if field == .about { aboutDraft = $0 } else { workdirDraft = $0 } })
  }

  private func commit(_ field: Field) {
    switch field {
    case .about:
      guard let value = aboutDraft else { return }
      aboutDraft = nil
      guard value != agent.about else { return }
      agent.about = value
    case .workdir:
      guard let value = workdirDraft else { return }
      workdirDraft = nil
      guard value != agent.defaultWorkdir else { return }
      agent.defaultWorkdir = value
    }
    store.save()
  }

  private var permissionChooser: some View {
    let current = BotPermissionMode.resolve(agent.permissionMode)
    let rowShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    return VStack(alignment: .leading, spacing: 0) {
      Text("权限").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textTertiary)
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
      ForEach(BotPermissionMode.allCases, id: \.rawValue) { mode in
        Button {
          agent.permissionMode = mode.rawValue
          store.save()
          showPermissions = false
        } label: {
          HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text(mode.label).font(.system(size: 14, weight: .regular))
                .foregroundStyle(Theme.Palette.textPrimary)
              Text(mode.detail).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if current == mode {
              Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary).padding(.top, 2)
            }
          }
          .padding(.horizontal, 8).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
          .background(current == mode ? Theme.Palette.menuSelection.opacity(0.92) : .clear, in: rowShape)
          .contentShape(rowShape)
        }
        .buttonStyle(.plain)
      }
      if agent.runtime != .claude {
        Text(agent.runtime == .codex
          ? "Codex 只区分「跳过」与「询问」：跳过审批 / 拒绝需审批 → never；其余 → on-request。"
          : "当前运行时不会读取此设置。")
          .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 4)
      }
    }
    .padding(.horizontal, 4).padding(.bottom, 4).frame(width: 288, alignment: .leading)
    .popoverPlate(shadow: 0, lift: 0)
  }

  private var harnessValue: String {
    "\(agent.runtime.chooserLabel) · \(agent.model.isEmpty ? "CLI 默认" : agent.model)"
  }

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

  private func settingRow<Control: View>(_ title: String, detail: String, detailLimit: Int? = nil,
    @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).foregroundStyle(Theme.Palette.textPrimary)
        Text(detail).foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(detailLimit).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      control()
    }
    .font(Theme.Typography.meta).padding(.vertical, 7).contentShape(Rectangle())
  }

  private func row(_ title: String, detail: String, value: String) -> some View {
    settingRow(title, detail: detail, detailLimit: 2) {
      Text(value).foregroundStyle(.secondary).lineLimit(1).fixedSize()
      Image(systemName: "chevron.right").font(Theme.Typography.micro).foregroundStyle(.secondary)
    }
  }

  private func fieldRow(_ title: String, detail: String, placeholder: String, field: Field) -> some View {
    settingRow(title, detail: detail) {
      TextField(placeholder, text: draft(field))
        .focused($focusedField, equals: field).onSubmit { commit(field) }
        .textFieldStyle(.plain).multilineTextAlignment(.trailing)
        .frame(maxWidth: 190).padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
        .gHairlineBorder(7).disabled(thread.archived)
    }
  }

  private func pickerRow<Content: View>(_ title: String, detail: String, selection: Binding<Int>,
    @ViewBuilder content: () -> Content
  ) -> some View {
    settingRow(title, detail: detail) {
      Picker(title, selection: selection, content: content)
        .labelsHidden().fixedSize().disabled(thread.archived)
    }
  }
}
