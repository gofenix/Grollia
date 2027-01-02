import AppKit
import LokiCore
import SwiftData
import SwiftUI
import UserNotifications

@main
struct LokiApp: App {
  @Environment(\.openWindow) private var openWindow
  @NSApplicationDelegateAdaptor private var lifecycle: LokiLifecycle

  init() {
    LocalSpeechDuplexBackend.defaultTranscriber = { LocalMLXASR.shared }
    HostAppBootstrap.claimGUI()
  }

  var body: some Scene {
    Window("Loki", id: "workspace") {
      LokiRootView(lifecycle: lifecycle) { store in
        WorkspaceView(store: store, navigation: lifecycle.navigation)
      }
      .onAppear { [openWindow] in
        lifecycle.openWorkspace = { openWindow(id: "workspace") }
      }
    }
    .defaultSize(width: 1120, height: 820)
    .windowResizability(.automatic)
    .windowStyle(.hiddenTitleBar)
    .commands {
      CommandGroup(replacing: .newItem) {}
    }

    Settings {
      LokiRootView(lifecycle: lifecycle) { store in AppSettingsView(store: store) }
    }
  }
}

private struct LokiRootView<Content: View>: View {
  @ObservedObject var lifecycle: LokiLifecycle
  @ViewBuilder var content: (SessionStore) -> Content

  var body: some View {
    switch lifecycle.workspace {
    case nil:
      HStack(spacing: 0) {
        Theme.Palette.sidebar.frame(width: 260)
        Theme.Palette.canvas
      }
      .ignoresSafeArea()
    case .success(let workspace):
      content(workspace.store)
        .modelContainer(workspace.container)
    case .failure(let error):
      ContentUnavailableView(
        "无法打开本地存储", systemImage: "externaldrive.badge.exclamationmark",
        description: Text(error.localizedDescription)
      )
      .padding(40)
    }
  }
}

@MainActor @Observable final class LokiNavigation {
  struct Request: Equatable {
    let destination: BotNoticeDestination
    let id = UUID()
  }
  var pending: Request?
}

@MainActor private final class LokiLifecycle: NSObject, ObservableObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  let navigation = LokiNavigation()
  @Published private(set) var workspace: Result<(container: ModelContainer, store: SessionStore), Error>?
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
  private var openingWorkspace: Task<Void, Never>?
  private var automation: Task<Void, Never>?
  private var subscriptionBridge: SubscriptionNotificationBridge?
  private var wakeObserver: NSObjectProtocol?
  private var handlingWake = false

  var openWorkspace: (() -> Void)?

  func applicationWillFinishLaunching(_ notification: Notification) {
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(handleReopen(_:)), name: HostAppBootstrap.reopenNotification,
      object: nil, suspensionBehavior: .deliverImmediately)
    applyAppearanceOverride()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showWorkspace()
    return false
  }

  @objc private func handleReopen(_ notification: Notification) { showWorkspace() }

  private func showWorkspace() {
    if let window = NSApp.windows.first(where: {
      $0.canBecomeMain && $0.title == "Loki" && ($0.isVisible || $0.isMiniaturized)
    }) {
      if window.isMiniaturized { window.deminiaturize(nil) }
      window.makeKeyAndOrderFront(nil)
    } else {
      openWorkspace?()
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    UNUserNotificationCenter.current().delegate = self
    openingWorkspace = Task { @MainActor in
      defer { openingWorkspace = nil }
      await Task.yield()
      guard !Task.isCancelled else { return }
      // A yield can resume before the run loop commits the initial window.
      // Submit the shell before opening the store and laying out history.
      CATransaction.flush()
      do {
        workspace = .success(try await HostAppBootstrap.openDefaultWorkspace())
      } catch {
        workspace = .failure(error)
      }
      guard !Task.isCancelled else { return }
      startAutomation()
    }
  }

  private func startAutomation() {
    guard case .success(let workspace) = workspace else { return }
    let store = workspace.store
    SkydiveAppBridge.shared.homeLab.attach(store)
    let defaultDirectory = store.workspaceClient.catalog.threads.first {
      !$0.archived && !$0.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }?.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
    RuntimeInspector.warmInstalledCatalogs(directory: defaultDirectory)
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
    // Default path still owns the in-process store, so this process posts subscription notices.
    do {
      let bridge = SubscriptionNotificationBridge(
        store: store, center: SystemSubscriptionNotificationCenter())
      subscriptionBridge = bridge
      if wakeObserver == nil {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
          forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
          Task { @MainActor in await self?.handleWake() }
        }
      }
    }
    automation = Task { @MainActor in
      // Allow the first workspace frame to render before starting background sweeps.
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      await subscriptionBridge?.start()
      store.resumePendingWork()
      store.checkInitiative()
      await subscriptionBridge?.flush()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled else { break }
        store.tickDelegation()
        store.checkInitiative()
        await subscriptionBridge?.flush()
      }
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    Task { @MainActor in await subscriptionBridge?.refreshAuthorization() }
  }

  private func handleWake() async {
    guard !handlingWake, case .success(let workspace) = workspace else { return }
    handlingWake = true
    defer { handlingWake = false }
    await subscriptionBridge?.handleWake()
    workspace.store.tickDelegation()
    await subscriptionBridge?.flush()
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
      showWorkspace()
    }
  }

  private var terminating = false

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !terminating else { return .terminateLater }
    terminating = true
    Task {
      await SkydiveAppBridge.shared.shutdown()
      await LocalMLXASR.shared.unload()
      await LocalMLX.shared.unload()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  func applicationWillTerminate(_ notification: Notification) {
    DistributedNotificationCenter.default().removeObserver(self)
    openingWorkspace?.cancel()
    automation?.cancel()
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    subscriptionBridge?.detach()
    subscriptionBridge = nil
    if case .success(let workspace) = workspace {
      HostAppBootstrap.shutdown(store: workspace.store)
    } else {
      HostAppBootstrap.lock?.release()
    }
  }
}
