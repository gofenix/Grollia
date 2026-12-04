import IoriCore
import SwiftUI

/// The direct-chat details page. Each row is a file or a switch that already
/// does something; a row with nowhere to go is not on this page.
struct BotSettingsPane: View {
  @Bindable var agent: Agent
  let thread: ChatThread
  let store: SessionStore
  let harnessBlock: String?
  @Binding var revealMemory: Bool
  @State private var showSoul = false
  @State private var showMemory = false
  @State private var showHarness = false
  @State private var showPermissions = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // The page is split by what a setting reaches: this conversation, the
      // Bot, or the notices Iori sends about it.
      section {
        Button { showHarness = true } label: {
          row("模型与运行时", value: harnessValue, chevron: true)
        }
        .buttonStyle(.plain)
        .disabled(harnessBlock != nil)
        .popover(isPresented: $showHarness, arrowEdge: .leading) {
          HarnessModelChooser(agent: agent, thread: thread, store: store)
        }
        if let harnessBlock {
          Text(harnessBlock)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Button { showPermissions = true } label: {
          row("权限", value: BotPermissionMode.resolve(agent.permissionMode).label, chevron: true)
        }
        .buttonStyle(.plain)
        .disabled(thread.archived)
        .popover(isPresented: $showPermissions, arrowEdge: .leading) {
          permissionChooser
        }
        .help(BotPermissionMode.resolve(agent.permissionMode).detail)
        Button { showSoul = true } label: { row("灵魂", value: soulValue, chevron: true) }
          .buttonStyle(.plain)
        Button { showMemory = true } label: { row("记忆", value: memoryValue, chevron: true) }
          .buttonStyle(.plain)
          .help("和灵魂分开保存。整理记忆时会写入「记住…」。")
        if !agent.memoryTopics.isEmpty {
          topics
        }
      }
      section("这个 Bot") {
        fieldRow("领域关键词", text: $agent.domain, placeholder: "general 接收全部")
          .help("群聊里按关键词决定先问谁；general 表示都可接。")
        fieldRow("默认工作目录", text: $agent.defaultWorkdir, placeholder: "绝对路径")
          .help("新会话默认用这里。已打开的会话有自己的工作目录，在「活动 → 这台 Mac」里改。")
        HStack(spacing: 8) {
          Text("主动开口")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
            .fixedSize()
          Spacer(minLength: 8)
          Picker("主动开口", selection: $agent.proactiveMinutes) {
            Text("从不").tag(0)
            Text("安静 15 分钟").tag(15)
            Text("安静 1 小时").tag(60)
            Text("安静 1 天").tag(1440)
          }
          .labelsHidden()
          .fixedSize()
          .disabled(thread.archived)
        }
        .help("默认关闭。打开后，对话安静够久，它会自己找话说；没话说就安静。自己开口的消息会标成「自己说的」。")
        toggle("启用 Bot", isOn: botEnabled)
          .help("关闭后从名单隐藏并暂停自动运行。仍可搜索、聊天和手动运行常用任务。")
      }
      section("通知") {
        if store.notificationsDenied {
          Text("系统通知权限已关闭。可在「系统设置 → 通知 → Iori」重新打开；未读圆点不受影响。")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.warning)
            .fixedSize(horizontal: false, vertical: true)
        }
        toggle("通知", isOn: notificationsOn)
        Group {
          toggle("需要你批准时", isOn: $agent.notifyPermission)
          toggle("任务完成", isOn: $agent.notifyTaskDone)
          toggle("任务失败", isOn: $agent.notifyTaskFailed)
        }
        .disabled(!notificationsOn.wrappedValue)
        .padding(.leading, 16)
      }
    }
    .onChange(of: agent.domain) { _, _ in store.save() }
    .onChange(of: agent.defaultWorkdir) { _, _ in store.save() }
    .onChange(of: agent.proactiveMinutes) { _, _ in store.save() }
    .onChange(of: agent.notifyMute) { _, _ in store.save() }
    .onChange(of: agent.notifyPermission) { _, _ in store.save() }
    .onChange(of: agent.notifyTaskDone) { _, _ in store.save() }
    .onChange(of: agent.notifyTaskFailed) { _, _ in store.save() }
    .sheet(isPresented: $showSoul) {
      BotTextSheet(
        title: "灵魂",
        help: "会追加到系统提示中。修改后从下一次发送起生效，并重新建立底层上下文（当前聊天记录会保留）。",
        text: $agent.instructions,
        importTitle: "从工作区导入 CLAUDE.md",
        importText: { WorkspaceSoulImport.claudeMarkdown(in: thread.workingDirectory) },
        note: agent.originTemplateID.isEmpty ? nil
          : "来自模板「\(BotTemplates.name(id: agent.originTemplateID) ?? "手动创建")」v\(agent.originTemplateVersion)；模板之后的变化不会改这个 Bot。",
        save: { store.save() })
    }
    .sheet(isPresented: $showMemory) {
      BotTextSheet(
        title: "记忆",
        help: "和灵魂分开保存。之后的回合能读到它，空的时候不会注入。自动整理与「立即整理」在「活动 → 内务」。",
        text: $agent.memory,
        save: { store.save() })
    }
    .onAppear { presentRevealedMemory() }
    .onChange(of: revealMemory) { _, on in
      if on { presentRevealedMemory() }
    }
  }

  private func presentRevealedMemory() {
    guard revealMemory else { return }
    showMemory = true
    revealMemory = false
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

  /// What the Bot has been told to remember, one block per topic. It sits
  /// under the memory row it belongs to and only appears once there is one.
  private var topics: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("话题").font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
      ForEach(agent.memoryTopics.keys.sorted(), id: \.self) { key in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(key).font(Theme.Typography.metaMedium)
              .foregroundStyle(Theme.Palette.textPrimary)
            Spacer(minLength: 8)
            Button("删除") {
              var topics = agent.memoryTopics
              topics.removeValue(forKey: key)
              agent.memoryTopics = topics
              store.save()
            }
            .buttonStyle(QuietChipStyle())
            .disabled(thread.archived)
          }
          Text(agent.memoryTopics[key] ?? "")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
        if key != agent.memoryTopics.keys.sorted().last {
          Hairline()
        }
      }
    }
  }

  private var memory: String {
    agent.memory.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var soulValue: String {
    let text = agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return "无 · 可导入 CLAUDE.md" }
    return "已写 · \(text.count) 字"
  }
  private var memoryValue: String {
    let file = memory.isEmpty ? "无" : "已写 · \(memory.count) 字"
    let topics = agent.memoryTopics.count
    guard topics > 0 else { return file }
    return "\(file) · \(topics) 个话题"
  }
  private var harnessValue: String {
    let model = agent.model.isEmpty ? "CLI 默认" : agent.model
    return "\(agent.runtime.chooserLabel) · \(model)"
  }
  private var botEnabled: Binding<Bool> {
    Binding(get: { agent.enabled }, set: { store.setBotEnabled($0, for: agent) })
  }
  /// `notifyMute` is stored as the negative; the page shows one switch that
  /// turns the three notices under it on and off.
  private var notificationsOn: Binding<Bool> {
    Binding(get: { !agent.notifyMute }, set: { agent.notifyMute = !$0 })
  }

  private func section<Content: View>(_ title: String? = nil, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let title {
        Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      }
      VStack(alignment: .leading, spacing: 8) { content() }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .gSurface(Theme.Metrics.radiusCard)
        .gHairlineBorder(Theme.Metrics.radiusCard)
    }
  }

  private func row(_ title: String, value: String, chevron: Bool) -> some View {
    HStack(spacing: 8) {
      Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
      Spacer(minLength: 8)
      Text(value).font(Theme.Typography.meta).foregroundStyle(.secondary).lineLimit(1)
      if chevron {
        Image(systemName: "chevron.right").font(Theme.Typography.micro).foregroundStyle(.secondary)
      }
    }
    .contentShape(Rectangle())
  }

  private func toggle(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        if let detail {
          Text(detail).font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 8)
      Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).disabled(thread.archived)
    }
  }

  /// One line, title on the left and the field on the right, so a field reads
  /// like the rows around it instead of a form block.
  private func fieldRow(_ title: String, text: Binding<String>, placeholder: String) -> some View {
    HStack(spacing: 8) {
      Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        .fixedSize()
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
  }
}

private struct BotTextSheet: View {
  let title: String
  let help: String
  @Binding var text: String
  var importTitle: String? = nil
  var importText: (() -> String?)? = nil
  /// One quiet line of provenance under the help text, such as where a Bot came from.
  var note: String? = nil
  let save: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var importNote: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(Theme.Typography.h2)
      Text(help).font(Theme.Typography.meta).foregroundStyle(.secondary)
      if let note {
        Text(note).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textTertiary)
      }
      if let importTitle, let importText {
        HStack {
          Button(importTitle) {
            if let imported = importText() {
              text = imported
              importNote = "已导入，点完成保存。"
            } else {
              importNote = "工作区里没有找到 CLAUDE.md。"
            }
          }
          .font(Theme.Typography.meta)
          if let importNote {
            Text(importNote).font(Theme.Typography.meta).foregroundStyle(.secondary)
          }
        }
      }
      TextEditor(text: $text).font(Theme.Typography.body)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .gSurface(Theme.Metrics.radiusCard)
        .gHairlineBorder(Theme.Metrics.radiusCard)
      HStack {
        Spacer()
        Button("完成") { save(); dismiss() }
          .buttonStyle(PrimaryButtonStyle())
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(22).frame(width: 460, height: 420)
    .background(Theme.Palette.canvas)
  }
}
