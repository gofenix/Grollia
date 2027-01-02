import AppKit
import LokiCore
import SwiftData

/// While the UI needs process-local models, only one process may own this store.
@MainActor
enum HostAppBootstrap {
  // Keep the GUI lease for the process lifetime, including the handoff to LokiHost.
  // Unlike the writer lock below, its identity never depends on the selected store.
  private static var guiLease: HostLock?
  private static let appID = Bundle.main.bundleIdentifier ?? "com.gofenix.Grollia"
  static let reopenNotification = Notification.Name(appID + ".showWorkspace")

  static func claimGUI() {
    let identity = URL.applicationSupportDirectory.appending(path: appID).appending(path: "gui")
    do {
      guiLease = try HostLock.acquire(storeURL: identity)
    } catch HostError.lockHeld {
      DistributedNotificationCenter.default().postNotificationName(
        reopenNotification, object: nil, userInfo: nil, deliverImmediately: true)
      exit(EXIT_SUCCESS)
    } catch {
      NSLog("Loki GUI lock failed: %@", error.localizedDescription)
      exit(EXIT_FAILURE)
    }
  }

  private(set) static var lock: HostLock?
  static let preference = "loki.backgroundHost"
  static var helperURL: URL {
    Bundle.main.bundleURL.appending(path: "Contents/Library/LoginItems/LokiHost.app")
  }

  static func resolvedLockURL() throws -> URL {
    #if DEBUG
    return try HostConfiguration.resolvedStoreURL(defaultToUserStore: true)
    #else
    return try HostConfiguration.resolvedStoreURL(environment: [:], defaultToUserStore: true)
    #endif
  }

  static func openDefaultWorkspace() async throws -> (container: ModelContainer, store: SessionStore) {
    let url = try resolvedLockURL()
    if let pid = HostLock.inspectHolder(storeURL: url),
       let owner = NSRunningApplication(processIdentifier: pid),
       owner.bundleIdentifier == HostConfiguration.defaultHostBundleIdentifier,
       owner.bundleURL?.resolvingSymlinksInPath() == helperURL.resolvingSymlinksInPath(),
       !owner.isTerminated {
      guard kill(pid, SIGTERM) == 0 || errno == ESRCH else { throw POSIXError(.EPERM) }
      let deadline = ContinuousClock.now + .seconds(12)
      while (!owner.isTerminated || HostLock.inspectHolder(storeURL: url) == pid) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    let acquired = try HostLock.acquire(storeURL: url)
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      try store.seedIfNeeded()
      lock = acquired
      return (container, store)
    } catch {
      acquired.release()
      throw error
    }
  }

  static func shutdown(store: SessionStore) {
    guard let acquired = lock else { return }
    store.cancelAll()
    let saved = store.save()
    acquired.release()
    lock = nil
    guard saved, UserDefaults.standard.bool(forKey: preference)
      || (try? HomeLabConfig.load().enabled) == true else { return }
    let helper = Process()
    helper.executableURL = helperURL.appending(path: "Contents/MacOS/LokiHost")
    var environment = ProcessInfo.processInfo.environment
    environment["LOKI_STORE_PATH"] = acquired.storeURL.path
    environment["LOKI_HOST_ROLE"] = HostRole.independent.rawValue
    environment["LOKI_HOST_XPC"] = "anonymous"
    helper.environment = environment
    do { try helper.run() } catch { NSLog("LokiHost launch failed: %@", error.localizedDescription) }
  }
}
