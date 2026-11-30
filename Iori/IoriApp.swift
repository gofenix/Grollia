import IoriCore
import SwiftData
import SwiftUI
import UserNotifications

@main
struct IoriApp: App {
  @NSApplicationDelegateAdaptor private var lifecycle: IoriLifecycle

  var body: some Scene {
    WindowGroup {
      switch lifecycle.workspace {
      case .success(let workspace):
        WorkspaceView(store: workspace.store)
          .modelContainer(workspace.container)
      case .failure(let error):
        ContentUnavailableView(
          "Could not open local storage", systemImage: "externaldrive.badge.exclamationmark",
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
  }
}

@MainActor private final class IoriLifecycle: NSObject, NSApplicationDelegate {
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
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    center.add(request)
  }

  func applicationWillTerminate(_ notification: Notification) {
    automation?.cancel()
    if case .success(let workspace) = workspace { workspace.store.cancelAll() }
  }
}
