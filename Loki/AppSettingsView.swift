import AppKit
import LokiCore
import SwiftData
import SwiftUI

struct AppSettingsView: View {
  let store: SessionStore
  @AppStorage("iori.appearance") private var appearance = "system"

  var body: some View {
    TabView {
      generalTab
        .tabItem { Label("通用", systemImage: "gearshape") }
      notificationsTab
        .tabItem { Label("通知", systemImage: "bell.badge") }
    }
    .frame(width: 520)
  }

  private var generalTab: some View {
    Form {
      Section("外观") {
        AppearancePicker(selection: $appearance)
          .onChange(of: appearance) { _, value in
            NSApp.appearance = AppAppearance.appearance(named: value)
          }
      }
      Section("已停用的 Bot") {
        if disabledBots.isEmpty {
          Text("没有停用的 Bot").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(disabledBots) { agent in
          HStack {
            AvatarView(style: agent.avatarStyle, size: 24)
            Text(agent.name)
            Spacer()
            Button("启用") { store.setBotEnabled(true, for: agent) }
              .buttonStyle(.borderless)
          }
        }
      }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var notificationsTab: some View {
    Form {
      Section {
        Toggle("通知", isOn: noticeBinding(\.mute, invert: true))
        Toggle("需要你批准时", isOn: noticeBinding(\.permission))
        Toggle("任务完成", isOn: noticeBinding(\.taskDone))
        Toggle("任务失败", isOn: noticeBinding(\.taskFailed))
      } footer: {
        if store.notificationsDenied {
          Text("系统通知权限已关闭。可在「系统设置 → 通知 → Loki」重新打开；未读圆点不受影响。")
        }
      }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var disabledBots: [Agent] {
    let bots = (try? store.context.fetch(FetchDescriptor<Agent>())) ?? []
    return bots.filter { !$0.enabled }
  }

  private func noticeBinding(
    _ field: WritableKeyPath<BotNoticePreferences, Bool>, invert: Bool = false
  ) -> Binding<Bool> {
    Binding(
      get: {
        let value = store.noticePreferences[keyPath: field]
        return invert ? !value : value
      },
      set: { on in
        store.noticePreferences[keyPath: field] = invert ? !on : on
        store.noticePreferences.save()
      })
  }

}

private enum AppearanceChoice: String, CaseIterable {
  case system, light, dark

  var title: String {
    switch self {
    case .system: "跟随系统"
    case .light: "浅色"
    case .dark: "深色"
    }
  }
}

private struct AppearancePicker: View {
  @Binding var selection: String

  var body: some View {
    HStack(spacing: 14) {
      ForEach(AppearanceChoice.allCases, id: \.self) { choice in
        let selected = choice.rawValue == selection
        Button {
          guard !selected else { return }
          Theme.Haptics.tap()
          selection = choice.rawValue
        } label: {
          VStack(spacing: 6) {
            AppearancePreview(choice: choice)
              .frame(height: 62)
              .padding(3)
              .background(selected ? Theme.Palette.selection : .clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
              .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                  .strokeBorder(selected ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
              }
            Text(choice.title).font(selected ? Theme.Typography.metaMedium : Theme.Typography.meta)
              .foregroundStyle(selected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
          }
          .frame(maxWidth: .infinity)
          .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .gAnimation(Theme.Motion.smooth, value: selected)
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain).accessibilityLabel("外观")
  }
}

private struct AppearancePreview: View {
  let choice: AppearanceChoice

  var body: some View {
    let outline = RoundedRectangle(cornerRadius: 7, style: .continuous)
    window(dark: choice == .dark)
      .overlay {
        if choice == .system {
          window(dark: true)
            .mask { Rectangle().scaleEffect(x: 0.5, y: 1, anchor: .trailing) }
        }
      }
      .clipShape(outline)
      .gHairlineBorder(7, color: .black.opacity(0.20))
      .accessibilityHidden(true)
  }

  private func window(dark: Bool) -> some View {
    let canvas = tone(dark ? 0x131312 : 0xFCFBF9)
    let sidebar = tone(dark ? 0x242422 : 0xE8E7E1)
    let ink = dark ? Color.white.opacity(0.22) : .black.opacity(0.14)
    return VStack(spacing: 0) {
      HStack(spacing: 2.5) {
        ForEach([0xFF5F57, 0xFEBC2E, 0x28C840] as [UInt32], id: \.self) { hex in
          Circle().fill(tone(hex)).frame(width: 4, height: 4)
        }
        Spacer(minLength: 0)
      }
      .padding(.leading, 6).frame(height: 13)
      .background(sidebar)
      HStack(spacing: 0) {
        VStack(spacing: 4) {
          Capsule().fill(ink).frame(height: 3)
          Capsule().fill(ink).frame(height: 3).padding(.trailing, 4)
          Spacer(minLength: 0)
        }
        .padding(5).frame(width: 25).frame(maxHeight: .infinity).background(sidebar)
        VStack(alignment: .leading, spacing: 4) {
          Capsule().fill(ink).frame(width: 25, height: 4)
          Capsule().fill(ink.opacity(0.65)).frame(height: 2)
          Capsule().fill(ink.opacity(0.65)).frame(height: 2).padding(.trailing, 12)
          Spacer(minLength: 0)
        }
        .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
    }
    .background(canvas)
  }

  private func tone(_ hex: UInt32) -> Color { Color(nsColor: NSColor(srgb: hex)) }
}

@MainActor
enum AppAppearance {
  static let key = "iori.appearance"

  static func saved() -> NSAppearance? {
    appearance(named: UserDefaults.standard.string(forKey: key) ?? "system")
  }

  static func appearance(named value: String) -> NSAppearance? {
    switch value {
    case "light": NSAppearance(named: .aqua)
    case "dark": NSAppearance(named: .darkAqua)
    default: nil
    }
  }
}
