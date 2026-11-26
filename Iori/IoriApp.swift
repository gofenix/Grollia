import IoriCore
import SwiftData
import SwiftUI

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
    // The roster carries the identity, so the window does not need a title bar
    // band of its own; the sidebar keeps its top inset clear for the traffic
    // lights instead of drawing a second row of chrome above the search field.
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
    if case .success(let workspace) = workspace { workspace.store.cancelAll() }
  }
}
