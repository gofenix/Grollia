import SwiftUI
import SwiftData
import GrolliaCore

@main
struct GrolliaApp: App {
    private let container: ModelContainer?
    private let startupError: String?

    init() {
        do {
            let container = try Persistence.makeContainer()
            try SessionStore(context: container.mainContext).seedIfNeeded()
            self.container = container
            startupError = nil
        } catch {
            container = nil
            startupError = error.localizedDescription
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container {
                WorkspaceView(context: container.mainContext)
                    .modelContainer(container)
            } else {
                ContentUnavailableView("Could not open local storage", systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(startupError ?? "Please reopen Grollia to try again."))
                    .padding(40)
            }
        }
        .defaultSize(width: 1120, height: 820)
        .windowResizability(.contentMinSize)
    }
}
