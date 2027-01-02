import Foundation

public enum ArbiterState: String, Codable, Sendable {
  case idle, running, softHeld, humanHeld, replanning, stopped
}
public enum DesktopActionKind: String, Codable, Sendable {
  case axClick, axShowMenu, axFocus, axSetText, axScroll, pointerClick, pointerDoubleClick, pointerRightClick
  case pointerScroll, typeText, keyCombo, openApp
}
public enum DesktopReceiptStatus: String, Codable, Sendable {
  case executed, rejected, staleGeneration, staleObservation, riskBlocked, confirmationRequired
  case cancelled, outcomeUnknown
}
public enum DesktopEffect: String, Codable, Sendable {
  case notDispatched, dispatched, verified, unknown
}
public enum DesktopRiskCategory: String, Codable, Sendable {
  case none, money, delete, send, security, confirm
}
public enum PreemptReason: String, Codable, Sendable {
  case voiceSoftHold, humanMouseMove, humanClickOrKey, doubleEsc, explicitStop, permissionRevoked
}

public struct DesktopCommand: Codable, Sendable, Equatable {
  public let actionID: UUID
  public let generation: UInt64
  public let observationID: UInt64
  public let kind: DesktopActionKind
  public let nodeID: String?
  public let expectedLabel: String?
  public let targetBounds: [Double]?
  public let pointX: Double?
  public let pointY: Double?
  public let text: String?
  public let keyCombo: [String]?
  public let scrollDeltaY: Double?
  public let appName: String?
  public let declaredRisk: String?
  public let targetBundleID: String?
  public let targetPID: Int32?
  public let summary: String?

  public init(
    actionID: UUID = UUID(),
    generation: UInt64,
    observationID: UInt64,
    kind: DesktopActionKind,
    nodeID: String? = nil,
    expectedLabel: String? = nil,
    targetBounds: [Double]? = nil,
    pointX: Double? = nil,
    pointY: Double? = nil,
    text: String? = nil,
    keyCombo: [String]? = nil,
    scrollDeltaY: Double? = nil,
    appName: String? = nil,
    declaredRisk: String? = nil,
    summary: String? = nil,
    targetBundleID: String? = nil,
    targetPID: Int32? = nil
  ) {
    self.actionID = actionID
    self.generation = generation
    self.observationID = observationID
    self.kind = kind
    self.nodeID = nodeID
    self.expectedLabel = expectedLabel
    self.targetBounds = targetBounds
    self.pointX = pointX
    self.pointY = pointY
    self.text = text
    self.keyCombo = keyCombo
    self.scrollDeltaY = scrollDeltaY
    self.appName = appName
    self.declaredRisk = declaredRisk
    self.targetBundleID = targetBundleID
    self.targetPID = targetPID
    self.summary = summary
  }
}

public struct DesktopActionReceipt: Codable, Sendable, Equatable {
  public let actionID: UUID
  public let generation: UInt64
  public let currentGeneration: UInt64
  public let status: DesktopReceiptStatus
  public let effect: DesktopEffect
  public let riskCategory: DesktopRiskCategory
  public let highlightRect: [Double]?
  public let message: String?
  public let durationMs: Int

  public init(
    actionID: UUID,
    generation: UInt64,
    currentGeneration: UInt64,
    status: DesktopReceiptStatus,
    effect: DesktopEffect,
    riskCategory: DesktopRiskCategory,
    highlightRect: [Double]? = nil,
    message: String? = nil,
    durationMs: Int
  ) {
    self.actionID = actionID
    self.generation = generation
    self.currentGeneration = currentGeneration
    self.status = status
    self.effect = effect
    self.riskCategory = riskCategory
    self.highlightRect = highlightRect
    self.message = message
    self.durationMs = durationMs
  }
}

public struct DesktopPreemptEvent: Codable, Sendable, Equatable {
  public let reason: PreemptReason
  public let previousGeneration: UInt64
  public let generation: UInt64
  public let state: ArbiterState
  public let releasedInputs: [String]
  public let timestampMs: UInt64

  public init(
    reason: PreemptReason,
    previousGeneration: UInt64,
    generation: UInt64,
    state: ArbiterState,
    releasedInputs: [String],
    timestampMs: UInt64
  ) {
    self.reason = reason
    self.previousGeneration = previousGeneration
    self.generation = generation
    self.state = state
    self.releasedInputs = releasedInputs
    self.timestampMs = timestampMs
  }
}

public struct PendingDesktopConfirmation: Codable, Sendable, Equatable {
  public let actionID: UUID
  public let generation: UInt64
  public let riskCategory: DesktopRiskCategory
  public let targetLabel: String
  public let summary: String
  public let targetFingerprint: String
  public let amountOrRecipient: String?
  public let expiresAt: Date

  public init(
    actionID: UUID,
    generation: UInt64,
    riskCategory: DesktopRiskCategory,
    targetLabel: String,
    summary: String,
    targetFingerprint: String,
    amountOrRecipient: String? = nil,
    expiresAt: Date
  ) {
    self.actionID = actionID
    self.generation = generation
    self.riskCategory = riskCategory
    self.targetLabel = targetLabel
    self.summary = summary
    self.targetFingerprint = targetFingerprint
    self.amountOrRecipient = amountOrRecipient
    self.expiresAt = expiresAt
  }
}

public struct DesktopTargetContext: Codable, Sendable, Equatable {
  public let label: String
  public let containerContext: String
  public let bounds: [Double]?
  public let nodeID: String?
  public let isProtected: Bool
  public let identity: String

  public init(
    label: String,
    containerContext: String = "",
    bounds: [Double]? = nil,
    nodeID: String? = nil,
    identity: String = "", isProtected: Bool = false
  ) {
    self.label = label
    self.containerContext = containerContext
    self.bounds = bounds
    self.nodeID = nodeID
    self.isProtected = isProtected
    self.identity = identity
  }
}

public struct DesktopStatus: Codable, Sendable, Equatable {
  public let generation: UInt64
  public let state: ArbiterState
  public let latestObservationID: UInt64

  public init(
    generation: UInt64,
    state: ArbiterState,
    latestObservationID: UInt64
  ) {
    self.generation = generation
    self.state = state
    self.latestObservationID = latestObservationID
  }
}

public enum SkydiveControlMode: String, Codable, Sendable, CaseIterable {
  case fullControl, backgroundOnly, guideOnly
}

public struct DesktopAnnotation: Codable, Sendable, Equatable, Identifiable {
  public enum Style: String, Codable, Sendable { case spotlight, callout, arrow }
  public let id: UUID
  public let rect: [Double]
  public let label: String
  public let stepNumber: Int?
  public let style: Style
  public let ttlSeconds: Double

  public init(id: UUID = UUID(), rect: [Double], label: String, stepNumber: Int? = nil,
    style: Style = .spotlight, ttlSeconds: Double = 5.0
  ) {
    self.id = id
    self.rect = rect
    self.label = label
    self.stepNumber = stepNumber
    self.style = style
    self.ttlSeconds = ttlSeconds
  }
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(id: values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
      rect: values.decode([Double].self, forKey: .rect), label: values.decode(String.self, forKey: .label),
      stepNumber: values.decodeIfPresent(Int.self, forKey: .stepNumber),
      style: values.decodeIfPresent(Style.self, forKey: .style) ?? .callout,
      ttlSeconds: values.decodeIfPresent(Double.self, forKey: .ttlSeconds) ?? 5)
  }
}

public struct DesktopCursorGlide: Sendable, Equatable {
  public let from: CGPoint
  public let to: CGPoint
  public let actionLabel: String
  public let isClick: Bool
  public let durationMs: Int

  public init(from: CGPoint, to: CGPoint, actionLabel: String, isClick: Bool, durationMs: Int) {
    self.from = from
    self.to = to
    self.actionLabel = actionLabel
    self.isClick = isClick
    self.durationMs = durationMs
  }
}
