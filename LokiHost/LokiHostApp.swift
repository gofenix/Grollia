import AppKit
import Foundation
import LokiCore
import UserNotifications

@main
enum LokiHostApp {
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let delegate = LokiHostDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}

@MainActor
final class LokiHostDelegate: NSObject, NSApplicationDelegate {
  private var runtime: HostRuntime?
  private var service: HostXPCService?
  private var wakeObserver: NSObjectProtocol?
  private var startup: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    do {
      let started = try HostProcess.runIndependentHost()
      runtime = started.runtime
      service = started.service
      started.runtime.startIndependentHomeLab()
      if let store = started.runtime.store {
        started.runtime.installSubscriptionNotifications(
          center: SystemSubscriptionNotificationCenter())
        UNUserNotificationCenter.current().delegate = self
        _ = store
      }
      if wakeObserver == nil {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
          forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
          Task { @MainActor in await self?.runtime?.handleWake() }
        }
      }
      startup = Task { @MainActor in
        await started.runtime.startSubscriptionNotifications()
        try? started.runtime.checkInitiative()
        await started.runtime.subscriptionNotifications?.flush()
      }
    } catch {
      FileHandle.standardError.write(Data("LokiHost failed: \(error.localizedDescription)\n".utf8))
      NSApp.terminate(nil)
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  private var stopping = false

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !stopping else { return .terminateLater }
    guard let runtime else { return .terminateNow }
    stopping = true
    startup?.cancel()
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    runtime.stopAccepting()
    service = nil
    Task { @MainActor in
      await runtime.stop()
      self.runtime = nil
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

extension LokiHostDelegate: UNUserNotificationCenterDelegate {}
