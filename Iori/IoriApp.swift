import AppKit
import IoriCore
import SwiftData
import SwiftUI
import UserNotifications

@main
struct IoriApp: App {
  @NSApplicationDelegateAdaptor private var lifecycle: IoriLifecycle

  var body: some Scene {
    Window("Iori", id: "workspace") {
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
    // `.contentMinSize` let a tall detail column push the window's own minimum
    // height past the screen, which macOS then persisted as a split view taller
    // than any display. The explicit frame minimum below is enough.
    .windowResizability(.automatic)
    // The roster carries the identity, so the window does not grow a title-bar
    // band of its own. The sidebar and the conversation title share the
    // traffic-light row instead of sitting a second strip below it.
    .windowStyle(.hiddenTitleBar)
    .commands {
      CommandGroup(after: .appInfo) {
        Button("应用连接…") {
          lifecycle.navigation.openConnections = true
        }
        .disabled({
          if case .success = lifecycle.workspace { return false }
          return true
        }())
      }
    }

    WindowGroup("会话窗口", id: DetachedConversationWindow.sceneID, for: UUID.self) { $threadID in
      if let threadID, case .success(let workspace) = lifecycle.workspace {
        DetachedConversationWindow(threadID: threadID, store: workspace.store)
          .modelContainer(workspace.container)
      }
    }
    .defaultSize(width: 760, height: 720)
    .defaultLaunchBehavior(.suppressed)
    .commandsRemoved()
  }
}

@MainActor @Observable final class IoriNavigation {
  struct Request: Equatable {
    let destination: BotNoticeDestination
    let id = UUID()
  }
  var pending: Request?
  /// The workspace window opens the connections sheet. The app menu sets this.
  var openConnections = false
  @ObservationIgnored var openWorkspace: (() -> Void)?
}

@MainActor private final class IoriLifecycle: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  let navigation = IoriNavigation()
  lazy var workspace: Result<(container: ModelContainer, store: SessionStore), Error> = Result {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    let storePath = environment["IORI_STORE_PATH"] ?? environment["GROLLIA_STORE_PATH"]
    let container = try Persistence.makeContainer(at: storePath.map { URL(filePath: $0) })
    #else
    let container = try Persistence.makeContainer()
    #endif
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    return (container, store)
  }
  private var automation: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    UNUserNotificationCenter.current().delegate = self
    guard case .success(let workspace) = workspace else { return }
    let store = workspace.store
    store.onNotice = { notice in
      let center = UNUserNotificationCenter.current()
      center.getNotificationSettings { settings in
        switch settings.authorizationStatus {
        case .notDetermined:
          center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            Self.post(notice, center: center)
          }
        case .authorized, .provisional:
          Self.post(notice, center: center)
        default:
          break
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
        $0.canBecomeMain && $0.title == "Iori" && ($0.isVisible || $0.isMiniaturized)
      }) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
      } else if let openWorkspace = navigation.openWorkspace {
        openWorkspace()
        NSApp.activate(ignoringOtherApps: true)
      }
      // On cold launch SwiftUI creates the main window. It consumes the
      // pending destination in onChange(initial:) once the workspace mounts.
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    automation?.cancel()
    if case .success(let workspace) = workspace { workspace.store.cancelAll() }
  }
}
