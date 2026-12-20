import Foundation

/// One delivery per direct reply. Source text stays in the conversation, not in this receipt.
struct HandoffDelivery: Codable {
  enum Status: String, Codable { case pending, injected, inline }
  let runtime: RuntimeKind
  var sessionID: String?
  var status: Status = .pending
  let strategy: String
  let firstSequence: Int
  let lastSequence: Int
  let itemIDs: [String]
  let omittedIDs: [String]
  var updatedAt = Date.now

  init(runtime: RuntimeKind, sessionID: String?, plan: ContextHandoff.Plan, history: [Message]) {
    self.runtime = runtime
    self.sessionID = sessionID
    strategy = sessionID == nil ? "full_thread_summary" : "delta_since_target_last_seen"
    firstSequence = history.first?.sequence ?? 0
    lastSequence = history.last?.sequence ?? 0
    itemIDs = plan.selected.map(\.id)
    omittedIDs = plan.omitted.map(\.id)
  }

  var isAcknowledged: Bool { status == .injected || status == .inline }
  var isUncertain: Bool { status == .pending }

  /// A receipt may bind a session only while delivery is still pending.
  mutating func bind(sessionID: String) -> Bool {
    guard status == .pending, !sessionID.isEmpty else { return false }
    self.sessionID = sessionID
    updatedAt = .now
    return true
  }

  /// Confirm delivery only after the same native session acknowledges it.
  /// Injected receipts must already be bound; a lost or mismatched receipt
  /// stays pending and cannot advance the cursor.
  mutating func acknowledge(_ next: Status, sessionID: String?) -> Bool {
    guard status == .pending, next == .injected || next == .inline else { return false }
    if next == .injected {
      guard let sessionID, let bound = self.sessionID, bound == sessionID else { return false }
    } else {
      if let sessionID, let bound = self.sessionID, bound != sessionID { return false }
      if self.sessionID == nil { self.sessionID = sessionID }
    }
    status = next
    updatedAt = .now
    return true
  }

  func canAdvanceMainCursor(boundSession: String?) -> Bool {
    isAcknowledged && sessionID != nil && sessionID == boundSession
  }
}

extension Run {
  var handoffDelivery: HandoffDelivery? {
    get { StoredJSON.decode(handoffDeliveryData) }
    set { handoffDeliveryData = newValue.flatMap { try? JSONEncoder().encode($0) } }
  }

  func hasReported(to session: String?, runtime: String?) -> Bool {
    guard let session else { return false }
    guard let runtime, let targets: [String: String] = StoredJSON.decode(workerReportTargets) else {
      return reportedToSessionID == session
    }
    return targets[runtime] == session || targets["legacy"] == session
  }

  func recordReport(to session: String, runtime: String?) {
    var targets: [String: String] = StoredJSON.decode(workerReportTargets) ?? [:]
    if targets.isEmpty { targets["legacy"] = reportedToSessionID }
    targets[runtime ?? "legacy"] = session
    workerReportTargets = StoredJSON.encode(targets)
    reportedToSessionID = session
  }
}

struct HandoffHistory {
  var delivered = Set<String>()
  var omitted = Set<String>()
  var uncertain = false

  init(messages: [Message], runtime: RuntimeKind, sessionID: String?) {
    guard let sessionID else { return }
    for message in messages {
      guard let receipt = message.run?.handoffDelivery,
        receipt.runtime == runtime, receipt.sessionID == sessionID else { continue }
      if receipt.status == .pending { uncertain = true; continue }
      delivered.formUnion(receipt.itemIDs)
      omitted.formUnion(receipt.omittedIDs)
    }
    omitted.subtract(delivered)
  }

  var shouldRetireSession: Bool { uncertain }
}
