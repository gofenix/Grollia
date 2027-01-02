import AppKit
import LokiCore
import SwiftUI

struct AppSettingsView: View {
  let store: SessionStore
  private var workspace: WorkspaceClient { store.workspaceClient }
  @AppStorage("iori.appearance") private var appearance = "system"

  @AppStorage(HostAppBootstrap.preference) private var backgroundHost = false

  @State private var loginStatus: HostLoginItemStatus?
  @State private var loginError: String?

  private var loginDescription: String {
    if let loginError { return loginError }
    switch loginStatus?.state {
    case .enabled: return "已启用。登录后由后台进程检查订阅和到期任务。"
    case .awaitingApproval: return "等待批准。请在系统设置的“通用 → 登录项与扩展”中允许 Loki。"
    case .unavailable: return "系统尚未识别此登录项。可将 Loki 放入“应用程序”后再试。"
    default: return "登录后自动检查订阅和到期任务，无需打开主窗口。"
    }
  }

  private func loginConfiguration() throws -> HostConfiguration {
    HostConfiguration(storeURL: try HostAppBootstrap.resolvedLockURL(), allowLoginItemRegistration: true)
  }

  private func refreshLoginStatus() {
    guard backgroundHost else { return }
    do {
      loginStatus = HostLoginItem.status(configuration: try loginConfiguration())
      loginError = nil
    } catch { loginError = error.localizedDescription }
  }

  @discardableResult
  private func changeLoginRegistration(_ enabled: Bool) -> Bool {
    do {
      let configuration = try loginConfiguration()
      if enabled {
        loginStatus = try HostLoginItem.register(configuration: configuration)
      } else {
        try HostLoginItem.unregister(configuration: configuration)
        loginStatus = HostLoginItem.status(configuration: configuration)
      }
      loginError = nil
      return true
    } catch {
      loginError = error.localizedDescription
      return false
    }
  }

  var body: some View {
    TabView {
      generalTab
        .tabItem { Label("通用", systemImage: "gearshape") }
      localTab
        .tabItem { Label("本地模型", systemImage: "cpu") }
      homeLabTab
        .tabItem { Label("Home Lab", systemImage: "house") }
      SkydiveSettingsView(model: SkydiveAppBridge.shared.model)
        .tabItem { Label("实时语音", systemImage: "waveform.circle") }
      notificationsTab
        .tabItem { Label("通知", systemImage: "bell.badge") }
    }
    .frame(width: 620, height: min(860, (NSScreen.main?.visibleFrame.height ?? 850) - 110))
    .onChange(of: backgroundHost, initial: true) { _, _ in
      SkydiveAppBridge.shared.homeLab.updateBackgroundStatus()
    }
    .onAppear { refreshLoginStatus() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshLoginStatus()
    }
  }

  private var generalTab: some View {
    Form {
      Section("外观") {
        AppearancePicker(selection: $appearance)
          .onChange(of: appearance) { _, value in
            NSApp.appearance = AppAppearance.appearance(named: value)
          }
      }
      Section {
        Toggle(isOn: Binding(get: { backgroundHost }, set: { enabled in
          guard enabled || changeLoginRegistration(false) else { return }
          backgroundHost = enabled
          refreshLoginStatus()
        })) {
          VStack(alignment: .leading, spacing: 4) {
            Text("退出 Loki 后继续检查订阅")
              .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
            Text("Mac 保持登录且唤醒时，后台进程会检查订阅并处理到期任务。")
              .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
          }
        }.toggleStyle(.switch)
        if backgroundHost {
          Toggle(isOn: Binding(get: { loginStatus?.requested == true }, set: { enabled in
            changeLoginRegistration(enabled)
          })) {
            VStack(alignment: .leading, spacing: 4) {
              Text("登录 Mac 时启动后台检查")
                .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
              Text(loginDescription).font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }.toggleStyle(.switch)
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
            Button("启用") { _ = workspace.apply(.setBotEnabled(agentID: agent.id, enabled: true)) }
              .buttonStyle(.borderless)
          }
        }
      }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var localTab: some View {
    Form {
      Section {
        LocalModelControls(management: true)
          .padding(.vertical, 8)
      } header: {
        Label("本地 · Qwen3 4B", systemImage: "cpu")
      } footer: {
        Text("MLX · 4 位量化 · 独立后台推理进程。打开本地会话时自动预热，空闲 5 分钟后退出进程并彻底释放内存。")
          .font(.system(size: 11)).foregroundStyle(.secondary)
      }
      Section {
        LocalModelControls(management: true, manager: .speech)
          .padding(.vertical, 8)
      } header: {
        Label("本地语音识别 · Qwen3-ASR 0.6B (4-bit)", systemImage: "waveform")
      } footer: {
        Text("免系统语音授权与云端密钥，支持 Mac 与手机端中英混说全双工语音识别")
          .font(.system(size: 11)).foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.top, 20)
    .padding(.horizontal, 24)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var homeLabTab: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text("Home Lab")
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(Theme.Palette.textPrimary)
        Text("在已配对的手机上与这台 Mac 的 Bot 对话。")
          .font(.system(size: 12))
          .foregroundStyle(Theme.Palette.textSecondary)
        HomeLabSettingsCard(model: SkydiveAppBridge.shared.homeLab.model)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 20)
      .padding(.vertical, 16)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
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

  private var disabledBots: [WorkspaceAgent] {
    workspace.catalog.agents.filter { !$0.enabled }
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

/// One operation across Settings, the model picker and the Bot inspector.
/// Closing a popover must not interrupt a download or hide its eventual error.
private protocol ManagedLocalModel: Actor {
  func status() async -> LocalMLXStatus
  func download() async throws
  func cancelDownload() async
  func unload() async
  func remove() async throws
}

extension LocalMLX: ManagedLocalModel {}
extension LocalMLXASR: ManagedLocalModel {}

@MainActor @Observable final class LocalModelManager {
  static let shared = LocalModelManager(LocalMLX.shared)
  static let speech = LocalModelManager(LocalMLXASR.shared)
  private let model: any ManagedLocalModel
  private init(_ model: any ManagedLocalModel) { self.model = model }
  var isSpeech: Bool { model is LocalMLXASR }
  private(set) var status: LocalMLXStatus?
  private(set) var errorMessage: String?
  private(set) var working = false
  private(set) var cancelling = false

  func refresh() async {
    status = await model.status()
  }

  func observe() async {
    while !Task.isCancelled {
      await refresh()
      try? await Task.sleep(for: working || status?.progress != nil ? .milliseconds(350) : .seconds(2))
    }
  }

  fileprivate func perform(_ operation: @escaping @Sendable (any ManagedLocalModel) async throws -> Void) {
    guard !working else { return }
    working = true
    errorMessage = nil
    Task {
      do {
        try await operation(model)
      } catch {
        if !cancelling { errorMessage = error.localizedDescription }
      }
      await refresh()
      cancelling = false
      working = false
    }
  }

  func cancel() {
    guard working, !cancelling else { return }
    cancelling = true
    Task { await model.cancelDownload() }
  }
}

struct LocalModelControls: View {
  var management = false
  @State private var confirmRemoval = false
  var manager = LocalModelManager.shared
  private var size: String { manager.isSpeech ? "678 MB" : "2.3 GB" }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let status = manager.status {
        if let progress = status.progress {
          HStack(spacing: 8) {
            Text(manager.cancelling ? "正在取消…" : "下载中 " + String(min(99, Int(progress * 100))) + "%")
              .monospacedDigit()
            Spacer(minLength: 0)
            Button("取消") { manager.cancel() }.disabled(manager.cancelling)
          }
          ProgressView(value: progress).tint(.primary).accessibilityLabel("模型下载进度")
        } else if status.installed {
          Text(status.busy ? "使用中" : status.loaded ? "已载入内存" : "已下载")
          if management {
            HStack(spacing: 8) {
              if status.loaded {
                Button("释放内存") { manager.perform { await $0.unload() } }
              }
              Button("移除模型…") { confirmRemoval = true }
            }
            .disabled(status.busy || manager.working)
          }
        } else {
          Button(manager.errorMessage == nil ? "下载模型（\(size)）" : "重新下载（\(size)）") {
            manager.perform { try await $0.download() }
          }
          .disabled(manager.working)
          Text(manager.isSpeech ? "从 Hugging Face 下载 mlx-community/Qwen3-ASR-0.6B-4bit。" : "从 Hugging Face 下载 mlx-community/Qwen3-4B-4bit。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      } else {
        Text("正在检查模型…")
      }
      if let error = manager.errorMessage {
        Text(error).font(.system(size: 11)).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      Text(manager.isSpeech ? "约 678 MB · 首次识别时载入，空闲 5 分钟后释放内存。" : "下载后可离线文字单聊，不支持附件、工具或群聊。")
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .font(.system(size: 13)).foregroundStyle(.primary)
    .frame(maxWidth: .infinity, alignment: .leading)
    .task { await manager.observe() }
    .alert(manager.isSpeech ? "移除 Qwen3-ASR 0.6B？" : "移除 Qwen3 4B？", isPresented: $confirmRemoval) {
      Button("移除", role: .destructive) { manager.perform { try await $0.remove() } }
      Button("取消", role: .cancel) {}
    } message: {
      Text("所有 Bot 将无法使用此模型，重新下载后可以恢复。已保存的对话会保留。")
    }
  }
}
