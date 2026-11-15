import GrolliaCore
import SwiftData
import SwiftUI

@main
struct GrolliaApp: App {
  private let container: ModelContainer?
  private let startupError: String?
  private let store: SessionStore?

  init() {
    do {
      let container = try Persistence.makeContainer()
      let store = SessionStore(context: container.mainContext)
      try store.seedIfNeeded()
      self.store = store
      self.container = container
      startupError = nil
    } catch {
      container = nil
      store = nil
      startupError = error.localizedDescription
    }
  }

  var body: some Scene {
    WindowGroup {
      if let container, let store {
        WorkspaceView(store: store)
          .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
          ) { _ in
            store.cancelAll()
          }
          .modelContainer(container)
      } else {
        ContentUnavailableView(
          "Could not open local storage", systemImage: "externaldrive.badge.exclamationmark",
          description: Text(startupError ?? "Please reopen Grollia to try again.")
        )
        .padding(40)
      }
    }
    .defaultSize(width: 1120, height: 820)
    .windowResizability(.contentMinSize)
  }
}
