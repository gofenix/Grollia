import IoriCore
import SwiftData
import SwiftUI

/// The app-wide settings window. Grok keeps notifications, appearance and the
/// list of paused Bots here rather than on each Bot's page.
struct AppSettingsView: View {
  let store: SessionStore
  @AppStorage("iori.appearance") private var appearance = "system"

  var body: some View {
    TabView {
      generalTab
        .tabItem { Text("通用") }
      notificationsTab
        .tabItem { Text("通知") }
    }
    .frame(width: 520, height: 380)
  }

  private var generalTab: some View {
    Form {
      Picker("外观", selection: $appearance) {
        Text("跟随系统").tag("system")
        Text("浅色").tag("light")
        Text("深色").tag("dark")
      }
      .onChange(of: appearance) { _, value in
        NSApp.appearance = AppAppearance.appearance(named: value)
      }
      Section("已停用的 Bot") {
        if disabledBots.isEmpty {
          Text("没有停用的 Bot")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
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
          Text("系统通知权限已关闭。可在「系统设置 → 通知 → Iori」重新打开；未读圆点不受影响。")
        }
      }
    }
    .formStyle(.grouped)
  }

  private var disabledBots: [Agent] {
    let bots = (try? store.context.fetch(FetchDescriptor<Agent>())) ?? []
    return bots.filter { !$0.enabled }
  }

  /// A toggle's binding for one app-wide notice switch. `mute` is stored as
  /// the negative, so its toggle is inverted.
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

/// The appearance choice from the settings window: follow the system, or pin
/// light or dark for this app only.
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
