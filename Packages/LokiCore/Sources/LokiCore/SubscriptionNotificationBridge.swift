import Foundation
import UserNotifications

public enum SubscriptionNotificationAuthorization: Equatable, Sendable {
  case notDetermined
  case denied
  case authorized
}

/// Injectable notification center. Tests supply a fake; production uses the system center.
@MainActor
public protocol SubscriptionNotificationCenter: AnyObject {
  func authorizationStatus() async -> SubscriptionNotificationAuthorization
  func requestAuthorization() async -> Bool
  func add(_ request: UNNotificationRequest) async throws
  func pendingIdentifiers() async -> Set<String>
  func deliveredIdentifiers() async -> Set<String>
}

@MainActor
public final class SystemSubscriptionNotificationCenter: SubscriptionNotificationCenter {
  private let center: UNUserNotificationCenter

  public init(center: UNUserNotificationCenter = .current()) {
    self.center = center
  }

  public func authorizationStatus() async -> SubscriptionNotificationAuthorization {
    await withCheckedContinuation { continuation in
      center.getNotificationSettings { settings in
        continuation.resume(returning: Self.map(settings.authorizationStatus))
      }
    }
  }

  public func requestAuthorization() async -> Bool {
    await withCheckedContinuation { continuation in
      center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
        continuation.resume(returning: granted)
      }
    }
  }

  public func add(_ request: UNNotificationRequest) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      center.add(request) { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  public func pendingIdentifiers() async -> Set<String> {
    await withCheckedContinuation { continuation in
      center.getPendingNotificationRequests { requests in
        continuation.resume(returning: Set(requests.map(\.identifier)))
      }
    }
  }

  public func deliveredIdentifiers() async -> Set<String> {
    await withCheckedContinuation { continuation in
      center.getDeliveredNotifications { notifications in
        continuation.resume(returning: Set(notifications.map(\.request.identifier)))
      }
    }
  }

  nonisolated private static func map(_ status: UNAuthorizationStatus) -> SubscriptionNotificationAuthorization {
    switch status {
    case .authorized, .provisional, .ephemeral:
      return .authorized
    case .denied:
      return .denied
    default:
      return .notDetermined
    }
  }
}

/// Shared LokiApp / independent Host bridge. Posts with `notice.identifier` and
/// acknowledges only after a verified add or a pending/delivered lookup of that id.
@MainActor
public final class SubscriptionNotificationBridge {
  public private(set) var attached = false
  private weak var store: SessionStore?
  private let center: any SubscriptionNotificationCenter
  private var inFlight: [UUID: Task<Void, Never>] = [:]
  private var reconciling = false

  public init(store: SessionStore, center: any SubscriptionNotificationCenter) {
    self.store = store
    self.center = center
  }

  public func attach() {
    guard !attached, let store else { return }
    attached = true
    store.setSubscriptionDeliveryHandler { [weak self] notice in
      self?.enqueue(notice)
    }
  }

  public func detach() {
    store?.setSubscriptionDeliveryHandler(nil)
    attached = false
    for task in inFlight.values { task.cancel() }
    inFlight.removeAll()
  }

  public func start() async {
    attach()
    await refreshAuthorization()
    await reconcileUnknownDeliveries()
  }

  /// Wake path: re-check OS receipts first, then tick subscriptions immediately.
  public func handleWake() async {
    attach()
    await refreshAuthorization()
    await reconcileUnknownDeliveries()
    guard attached, !Task.isCancelled else { return }
    store?.tickSubscriptions()
  }

  public func flush() async {
    let tasks = Array(inFlight.values)
    for task in tasks { await task.value }
  }

  public func refreshAuthorization() async {
    guard let store else { return }
    switch await center.authorizationStatus() {
    case .authorized:
      store.notificationsDenied = false
    case .denied:
      store.notificationsDenied = true
    case .notDetermined:
      store.notificationsDenied = false
    }
  }

  /// Looks up the same identifier in pending and delivered lists. Missing ids stay unknown.
  public func reconcileUnknownDeliveries() async {
    guard let store, !reconciling else { return }
    reconciling = true
    defer { reconciling = false }
    let pending = await center.pendingIdentifiers()
    let delivered = await center.deliveredIdentifiers()
    let known = pending.union(delivered)
    for notice in store.pendingSubscriptionDeliveries() where known.contains(notice.identifier) {
      _ = store.acknowledgeSubscriptionDelivery(notice.identifier, receipt: notice.identifier)
    }
  }

  public static func request(for notice: SubscriptionDeliveryNotice) -> UNNotificationRequest {
    let content = UNMutableNotificationContent()
    content.title = notice.title
    content.body = notice.body
    content.userInfo["thread"] = notice.threadID.uuidString
    if let messageID = notice.messageID {
      content.userInfo["message"] = messageID.uuidString
    }
    content.userInfo["subscriptionDelivery"] = notice.identifier
    return UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil)
  }

  private func enqueue(_ notice: SubscriptionDeliveryNotice) {
    let id = UUID()
    inFlight[id] = Task { @MainActor [weak self] in
      await self?.deliver(notice)
      self?.inFlight[id] = nil
    }
  }

  private func deliver(_ notice: SubscriptionDeliveryNotice) async {
    guard let store else { return }
    if store.noticePreferences.mute || store.notificationsDenied { return }
    if await center.authorizationStatus() == .notDetermined {
      store.notificationsDenied = !(await center.requestAuthorization())
    }
    guard !Task.isCancelled, attached, !store.notificationsDenied else { return }
    let pending = await center.pendingIdentifiers()
    let delivered = await center.deliveredIdentifiers()
    if pending.contains(notice.identifier) || delivered.contains(notice.identifier) {
      _ = store.acknowledgeSubscriptionDelivery(notice.identifier, receipt: notice.identifier)
      return
    }
    guard !Task.isCancelled, attached, !store.noticePreferences.mute else { return }
    do {
      try await center.add(Self.request(for: notice))
      _ = store.acknowledgeSubscriptionDelivery(notice.identifier, receipt: notice.identifier)
    } catch {
      // Keep unknown. Do not retry the same identifier from this bridge.
    }
  }
}
