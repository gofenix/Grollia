import AppKit
import LokiCore
import SwiftData
import SwiftUI
import UserNotifications

@main
struct LokiApp: App {
  @NSApplicationDelegateAdaptor private var lifecycle: LokiLifecycle

  var body: some Scene {
    Window("Loki", id: "workspace") {
      switch lifecycle.workspace {
      case .success(let workspace):
        WorkspaceView(store: workspace.store, navigation: lifecycle.navigation)
          .modelContainer(workspace.container)
      case .failure(let error):
        ContentUnavailableView(
          "无法打开本地存储", systemImage: "externaldrive.badge.exclamationmark",
          description: Text(error.localizedDescription)
        )
        .padding(40)
      }
    }
    .defaultSize(width: 1120, height: 820)
    .windowResizability(.automatic)
    .windowStyle(.hiddenTitleBar)

    WindowGroup("会话窗口", id: DetachedConversationWindow.sceneID, for: UUID.self) { $threadID in
      if let threadID, case .success(let workspace) = lifecycle.workspace {
        DetachedConversationWindow(threadID: threadID, store: workspace.store)
          .modelContainer(workspace.container)
      }
    }
    .defaultSize(width: 760, height: 720)
    .windowStyle(.hiddenTitleBar)
    .defaultLaunchBehavior(.suppressed)
    .commandsRemoved()

    Settings {
      if case .success(let workspace) = lifecycle.workspace {
        AppSettingsView(store: workspace.store)
      }
    }
  }
}

@MainActor @Observable final class LokiNavigation {
  struct Request: Equatable {
    let destination: BotNoticeDestination
    let id = UUID()
  }
  var pending: Request?
  @ObservationIgnored var openWorkspace: (() -> Void)?
}

@MainActor private final class LokiLifecycle: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  let navigation = LokiNavigation()
  lazy var workspace: Result<(container: ModelContainer, store: SessionStore), Error> = Result {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    let storePath = environment["LOKI_STORE_PATH"]
      ?? environment["IORI_STORE_PATH"] ?? environment["GROLLIA_STORE_PATH"]
    let container = try Persistence.makeContainer(at: storePath.map { URL(filePath: $0) })
    #else
    let container = try Persistence.makeContainer()
    #endif
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    return (container, store)
  }
  private func applyAppearanceOverride() {
    if let chosen = AppAppearance.saved() {
      NSApp.appearance = chosen
    }
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    switch environment["LOKI_APPEARANCE"] ?? environment["IORI_APPEARANCE"] ?? environment["GROLLIA_APPEARANCE"] {
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    default: break
    }
    #endif
  }
  private var automation: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    applyAppearanceOverride()
    UNUserNotificationCenter.current().delegate = self
    guard case .success(let workspace) = workspace else { return }
    let store = workspace.store
    store.onNotice = { notice in
      let center = UNUserNotificationCenter.current()
      center.getNotificationSettings { settings in
        switch settings.authorizationStatus {
        case .notDetermined:
          UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in store.notificationsDenied = !granted }
            guard granted else { return }
            Self.post(notice, center: UNUserNotificationCenter.current())
          }
        case .authorized, .provisional:
          Task { @MainActor in store.notificationsDenied = false }
          Self.post(notice, center: UNUserNotificationCenter.current())
        default:
          Task { @MainActor in store.notificationsDenied = true }
        }
      }
    }
    automation = Task { @MainActor in
      store.resumePendingWork()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled else { break }
        store.checkInitiative()
      }
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  nonisolated private static func post(_ notice: BotNotice, center: UNUserNotificationCenter) {
    let content = UNMutableNotificationContent()
    content.title = notice.title
    content.body = notice.body
    if let destination = notice.destination {
      content.userInfo["thread"] = destination.threadID.uuidString
      if let messageID = destination.messageID { content.userInfo["message"] = messageID.uuidString }
    }
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    center.add(request)
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let thread = response.notification.request.content.userInfo["thread"] as? String,
      let threadID = UUID(uuidString: thread)
    else { return }
    let message = response.notification.request.content.userInfo["message"] as? String
    let destination = BotNoticeDestination(threadID: threadID, messageID: message.flatMap(UUID.init(uuidString:)))
    await MainActor.run {
      navigation.pending = .init(destination: destination)
      if let window = NSApp.windows.first(where: {
        $0.canBecomeMain && $0.title == "Loki" && ($0.isVisible || $0.isMiniaturized)
      }) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
      } else if let openWorkspace = navigation.openWorkspace {
        openWorkspace()
        NSApp.activate(ignoringOtherApps: true)
      }
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    automation?.cancel()
    if case .success(let workspace) = workspace { workspace.store.cancelAll() }
  }
}
