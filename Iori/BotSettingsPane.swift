import IoriCore
import SwiftUI

/// The direct-chat details page. Each row is a file or a switch that already
/// does something; a row with nowhere to go is not on this page.
struct BotSettingsPane: View {
  @Bindable var agent: Agent
  let thread: ChatThread
  let store: SessionStore
  let harnessBlock: String?
  let computerValue: String
  let openComputer: () -> Void
  @State private var showSoul = false
  @State private var showMemory = false
  @State private var showConnectors = false
  @State private var showHarness = false
  @State private var connectorCount: Int?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      section("智能体") {
        if !agent.originTemplateID.isEmpty {
          row(
            "来自模板",
            value: BotTemplates.name(id: agent.originTemplateID) ?? "手动创建",
            chevron: false
          )
          .help("从模板 v\(agent.originTemplateVersion) 复制而来；模板之后的变化不会改这个 Bot。")
        }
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
        row("权限", value: "对话内审批", chevron: false)
          .help("超出这个范围的操作会在对话里请求批准。")
        Button(action: openComputer) {
          row("电脑", value: computerValue, chevron: true)
        }
        .buttonStyle(.plain)
        .help(computerValue)
        toggle("启用 Bot",
          detail: "关闭后从名单隐藏并暂停自动运行。仍可搜索、聊天和手动运行常用任务。",
          isOn: botEnabled)
      }
      section("计划") {
        HStack(spacing: 8) {
          Text("巡视").font(Theme.Typography.meta)
          Spacer(minLength: 8)
          Menu {
            ForEach(LookAroundChoice.all, id: \.stored) { choice in
              Button(choice.label) { agent.lookAroundEvery = choice.stored }
            }
          } label: {
            Text(LookAroundChoice.label(agent.lookAroundEvery))
              .font(Theme.Typography.meta).foregroundStyle(.secondary)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          Toggle("巡视", isOn: lookAroundOn).labelsHidden()
            .disabled(thread.archived || !agent.enabled)
        }
        if agent.lookAroundOn {
          Toggle("仅工作日", isOn: $agent.lookAroundWeekdays)
            .font(Theme.Typography.meta)
            .disabled(thread.archived || !agent.enabled)
          TextField("巡视重点", text: $agent.lookAroundFocus)
            .textFieldStyle(.roundedBorder)
            .font(Theme.Typography.meta)
        }
        if !agent.lookSuggestions.isEmpty {
          ForEach(agent.lookSuggestions) { item in
            VStack(alignment: .leading, spacing: 2) {
              Text(item.title).font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textPrimary)
              if !item.why.isEmpty {
                Text(item.why).font(Theme.Typography.meta).foregroundStyle(.secondary)
              }
              HStack(spacing: 12) {
                if !item.ask.isEmpty {
                  Button("发给它") { _ = store.send(item.ask, in: thread, preservingDraft: true) }
                    .disabled(thread.archived)
                }
                Button("忽略") { store.dismissLookSuggestion(item.id, agent: agent) }
              }
              .font(Theme.Typography.meta)
              .buttonStyle(.plain)
              .foregroundStyle(.secondary)
            }
          }
        }
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Text("记忆整理").font(Theme.Typography.meta)
            Text("读取上次整理后的对话并更新记忆。")
              .font(Theme.Typography.meta).foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
          Menu {
            Button("每晚") { agent.tidyEvery = "night" }
            Button("每周") { agent.tidyEvery = "week" }
          } label: {
            Text(TidyChoice.label(agent.tidyEvery))
              .font(Theme.Typography.meta).foregroundStyle(.secondary)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          Toggle("记忆整理", isOn: tidyOn).labelsHidden()
            .disabled(thread.archived || !agent.enabled)
        }
        if agent.tidyUndo != nil {
          Button("撤销上次整理") { _ = store.undoTidy(agent) }
            .font(Theme.Typography.meta)
            .buttonStyle(.plain)
        }
        if !agent.tidyError.isEmpty {
          Text(agent.tidyError).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
        }
      }
      section("灵魂与记忆") {
        Button { showSoul = true } label: { row("灵魂", value: soulValue, chevron: true) }
          .buttonStyle(.plain)
        Button { showMemory = true } label: { row("记忆", value: memoryValue, chevron: true) }
          .buttonStyle(.plain)
      }
      section("访问权限") {
        Button { showConnectors = true } label: {
          row("连接器", value: connectorValue, chevron: true)
        }
        .buttonStyle(.plain)
      }
      section("通知") {
        toggle("静音通知", detail: "不再发送系统通知。未读圆点仍会显示。", isOn: $agent.notifyMute)
        toggle("操作审批通知", detail: "当 Bot 或后台任务需要你批准时通知。", isOn: $agent.notifyPermission)
        toggle("任务完成", detail: "当后台任务完成时。", isOn: $agent.notifyTaskDone)
        toggle("任务失败通知", detail: "当后台任务失败时通知。", isOn: $agent.notifyTaskFailed)
      }
    }
    .onChange(of: agent.lookAroundEvery) { _, _ in store.save() }
    .onChange(of: agent.lookAroundFocus) { _, _ in store.save() }
    .onChange(of: agent.lookAroundWeekdays) { _, _ in store.save() }
    .onChange(of: agent.tidyEvery) { _, _ in store.save() }
    .onChange(of: agent.notifyMute) { _, _ in store.save() }
    .onChange(of: agent.notifyPermission) { _, _ in store.save() }
    .onChange(of: agent.notifyTaskDone) { _, _ in store.save() }
    .onChange(of: agent.notifyTaskFailed) { _, _ in store.save() }
    .sheet(isPresented: $showSoul) {
      BotTextSheet(title: "灵魂",
        help: "会追加到系统提示中。修改后从下一次发送起生效，并重新建立底层上下文（当前聊天记录会保留）。",
        text: $agent.instructions, save: { store.save() })
    }
    .sheet(isPresented: $showMemory) {
      BotTextSheet(title: "记忆",
        help: "和灵魂分开保存。之后的回合能读到它，空的时候不会注入。",
        text: $agent.memory, save: { store.save() })
    }
    .sheet(isPresented: $showConnectors, onDismiss: refreshConnectors) {
      AppConnectionsSheet(currentRuntime: agent.runtime)
    }
    .task { refreshConnectors() }
  }

  private var memory: String {
    agent.memory.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var soulValue: String { agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "无" : "已写" }
  private var memoryValue: String {
    let file = memory.isEmpty ? "无" : "1 个文件"
    let topics = agent.memoryTopics.count
    guard topics > 0 else { return file }
    return "\(file) · \(topics) 个话题"
  }
  private var connectorValue: String {
    guard agent.runtime == .pi else { return "当前运行时不使用" }
    return connectorCount.map { "本机 Pi · \($0) 个" } ?? "本机 Pi 共用"
  }
  private var harnessValue: String {
    let model = agent.model.isEmpty ? "默认" : agent.model
    return "\(agent.runtime.chooserLabel) · \(model)"
  }
  private var botEnabled: Binding<Bool> {
    Binding(get: { agent.enabled }, set: { store.setBotEnabled($0, for: agent) })
  }
  private var lookAroundOn: Binding<Bool> {
    Binding(get: { agent.lookAroundOn }, set: { on in
      agent.lookAroundOn = on
      if on { agent.lookAroundLastAt = .now }
      store.save()
    })
  }
  private var tidyOn: Binding<Bool> {
    Binding(get: { agent.tidyOn }, set: { on in
      agent.tidyOn = on
      if on {
        agent.tidyLastAt = .now
        agent.tidyError = ""
      }
      store.save()
    })
  }

  private func refreshConnectors() {
    connectorCount = (try? PiConnections().configuration().apps.count) ?? 0
  }

  private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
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

  private func toggle(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
        Text(detail).font(Theme.Typography.meta).foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Toggle(title, isOn: isOn).labelsHidden().disabled(thread.archived)
    }
  }
}

enum WorkdirLabel {
  /// The row is one line. A home path reads as `~`, and a long path keeps its last two parts.
  static func short(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "本地 Mac" }
    let home = NSHomeDirectory()
    let shown: String
    if trimmed == home {
      shown = "~"
    } else if trimmed.hasPrefix(home + "/") {
      shown = "~" + trimmed.dropFirst(home.count)
    } else {
      shown = trimmed
    }
    if shown.count <= 32 { return shown }
    let parts = shown.split(separator: "/").suffix(2)
    return "…/" + parts.joined(separator: "/")
  }
}

private enum LookAroundChoice {
  static let all: [(stored: String, label: String)] = [
    ("4h", "每 4 小时 8:00–20:00"),
    ("2h", "每 2 小时 8:00–20:00"),
    ("twice", "每天两次 8:00 和 13:00"),
    ("morning", "每天早上 8:00"),
  ]
  static func label(_ stored: String) -> String {
    all.first { $0.stored == stored }?.label ?? "每 4 小时 8:00–20:00"
  }
}

private enum TidyChoice {
  static func label(_ stored: String) -> String { stored == "week" ? "每周" : "每晚" }
}

private struct BotTextSheet: View {
  let title: String
  let help: String
  @Binding var text: String
  let save: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(Theme.Typography.h2)
      Text(help).font(Theme.Typography.meta).foregroundStyle(.secondary)
      TextEditor(text: $text).font(Theme.Typography.body)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      HStack {
        Spacer()
        Button("完成") { save(); dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(22).frame(width: 460, height: 420)
  }
}
