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
          .task {
            // A slow tick is enough: initiative is measured in minutes, and the
            // check itself is cheap and does nothing unless a bot opted in.
            while !Task.isCancelled {
              try? await Task.sleep(for: .seconds(30))
              guard !Task.isCancelled else { break }
              store.checkInitiative()
            }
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
