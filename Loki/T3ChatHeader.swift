import LokiCore
import SwiftUI

struct T3ChatHeader: View {
  let store: SessionStore
  let threadID: UUID
  let supportsVoice: Bool
  @State private var showVoiceHint = false
  let title: String
  var botName: String? = nil
  let avatar: AvatarStyle?
  var groupMembers: [WorkspaceMember] = []
  var agents: [WorkspaceAgent] = []
  var runtimeLabel: String? = nil
  var isUnverified = false
  let isInspectorOpen: Bool
  let activeInspectorTab: T3InspectorTab
  var leadingClearance: CGFloat = 0
  let onSelectTab: (T3InspectorTab) -> Void
  let onToggleInspector: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      if let avatar {
        AvatarView(style: avatar, size: 20)
      } else {
        RoomMark(members: groupMembers, agents: agents, size: 20)
      }
      HStack(spacing: 6) {
        if let botName, !botName.isEmpty, botName != title {
          Text(botName).foregroundStyle(Theme.Palette.textSecondary)
          Text("/").foregroundStyle(Theme.Palette.textTertiary)
        }
        Text(title).foregroundStyle(Theme.Palette.textPrimary).help(title)
      }
      .font(Theme.Typography.headerTitle).lineLimit(1)
      if let runtimeLabel, !runtimeLabel.isEmpty {
        ViewThatFits(in: .horizontal) {
          pill(runtimeLabel, color: Theme.Palette.textSecondary)
          Color.clear.frame(width: 0, height: 0)
        }.layoutPriority(-1)
      }
      if isUnverified {
        pill("未验证", color: Theme.Palette.warning)
      }
      Spacer(minLength: 0)
      HStack(spacing: 2) {
        let voice = SkydiveAppBridge.shared
        icon("waveform.circle", voice.model.isSessionActive ? "结束实时语音" : "实时语音",
          active: voice.model.isSessionActive) {
          if supportsVoice || voice.model.isSessionActive {
            voice.toggle(store: store, threadID: threadID)
          } else {
            showVoiceHint = true
          }
        }
        .onChange(of: threadID, initial: true) { _, id in
          voice.bind(store: store, threadID: id, available: supportsVoice)
        }
        .onChange(of: supportsVoice) { _, available in
          voice.bind(store: store, threadID: threadID, available: available)
        }
        .onDisappear { voice.unbind(threadID: threadID) }
        .popover(isPresented: $showVoiceHint, arrowEdge: .bottom) {
          Text("请在未归档的单聊中启动实时语音。")
            .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            .frame(width: 224, alignment: .leading).padding(14)
        }
        icon("books.vertical", "资料库", active: isInspectorOpen && activeInspectorTab == .library) {
          onSelectTab(.library)
        }
        icon("slider.horizontal.3", "Bot 设置", active: isInspectorOpen && activeInspectorTab == .settings) {
          onSelectTab(.settings)
        }
        icon("sidebar.right", "切换详情栏", active: isInspectorOpen, action: onToggleInspector)
      }.fixedSize()
    }
    .monospacedDigit()
    .padding(.leading, 12 + leadingClearance).padding(.trailing, 12)
    .frame(maxWidth: .infinity).frame(height: 44)
    .background(Theme.Palette.canvas)
    .overlay(alignment: .bottom) { Hairline() }
  }

  private func pill(_ text: String, color: Color) -> some View {
    Text(text).font(Theme.Typography.micro).foregroundStyle(color)
      .padding(.horizontal, 7).padding(.vertical, 3)
      .background(Theme.Palette.surface, in: Capsule()).fixedSize()
  }

  private func icon(_ symbol: String, _ label: String, active: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 13, weight: .medium))
        .foregroundStyle(active ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
        .frame(width: 28, height: 28)
        .background(active ? Theme.Palette.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
    .accessibilityLabel(label).accessibilityAddTraits(active ? .isSelected : []).help(label)
  }
}
