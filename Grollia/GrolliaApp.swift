import GrolliaCore
import SwiftData
import SwiftUI

@main
struct GrolliaApp: App {
  @NSApplicationDelegateAdaptor private var lifecycle: GrolliaLifecycle

  var body: some Scene {
    WindowGroup {
      switch lifecycle.workspace {
      case .success(let store):
        WorkspaceView(store: store)
          .modelContainer(store.context.container)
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
    // The roster carries the identity, so the window does not need a title bar
    // band of its own; the sidebar keeps its top inset clear for the traffic
    // lights instead of drawing a second row of chrome above the search field.
    .windowStyle(.hiddenTitleBar)
  }
}

@MainActor private final class GrolliaLifecycle: NSObject, NSApplicationDelegate {
  lazy var workspace: Result<SessionStore, Error> = Result {
    #if DEBUG
    let storePath = ProcessInfo.processInfo.environment["GROLLIA_STORE_PATH"]
    let container = try Persistence.makeContainer(at: storePath.map { URL(filePath: $0) })
    #else
    let container = try Persistence.makeContainer()
    #endif
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    return store
  }
  private var automation: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard case .success(let store) = workspace else { return }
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

  func applicationWillTerminate(_ notification: Notification) {
    automation?.cancel()
    if case .success(let store) = workspace { store.cancelAll() }
  }
}
