import Foundation
import Synchronization

public actor MacExecutionArbiter {
  public private(set) var generation: UInt64 = 1
  public private(set) var state: ArbiterState = .running
  public private(set) var latestObservationID: UInt64 = 0
  public private(set) var pendingConfirmations: [UUID: PendingDesktopConfirmation] = [:]
  private let executor: any DesktopActionExecuting
  private var monitor: MacPhysicalTakeoverMonitor?
  private var onHold: (@Sendable (PreemptReason) -> Void)?
  private var onReceipt: (@Sendable (DesktopActionReceipt, PendingDesktopConfirmation?) -> Void)?
  private var sessionID: UUID?
  private let listening = Mutex(false)
  // The tap can revoke a dispatch immediately, even before its actor message runs.
  private let activePermit = Mutex<DesktopDispatchPermit?>(nil)
  private var commands: [UUID: DesktopCommand] = [:]
  private var receipts: [UUID: DesktopActionReceipt] = [:]
  private var inFlight: UUID?

  public private(set) var controlMode: SkydiveControlMode = .fullControl
  private var onAnnotation: (@Sendable (DesktopAnnotation) -> Void)?
  private var sequenceDelay: Task<Void, Never>?
  private var sequencing = false

  public init(executor: any DesktopActionExecuting = MacDesktopExecutor(),
    onAnnotation: (@Sendable (DesktopAnnotation) -> Void)? = nil
  ) {
    self.onAnnotation = onAnnotation
    self.executor = executor
  }

  public func setControlMode(_ mode: SkydiveControlMode) {
    guard mode != controlMode else { return }
    controlMode = mode
    if sequencing || inFlight != nil || !pendingConfirmations.isEmpty {
      generation += 1
      sequenceDelay?.cancel()
      activePermit.withLock { $0?.invalidate() }
      invalidatePending(.staleGeneration)
      _ = executor.releaseAll()
    }
  }

  public func setOnAnnotation(_ callback: (@Sendable (DesktopAnnotation) -> Void)?) {
    onAnnotation = callback
  }

  public func emitAnnotation(_ annotation: DesktopAnnotation) {
    let rect = annotation.rect
    guard state != .humanHeld, state != .stopped, rect.count == 4, rect.allSatisfy(\.isFinite),
      rect[2] > rect[0], rect[3] > rect[1], annotation.ttlSeconds.isFinite, annotation.ttlSeconds > 0 else { return }
    onAnnotation?(annotation)
  }

  private var perception: MacScreenPerception?

  func connectCanvas(screen: MacScreenPerception, cursor: @escaping @Sendable (DesktopCursorGlide) -> Void,
    annotation: @escaping @Sendable (DesktopAnnotation) -> Void) {
    perception = screen
    (executor as? MacDesktopExecutor)?.setCursorHandler(cursor)
    setOnAnnotation(annotation)
  }

  func beginSession(id: UUID, mouse: Bool, escape: Bool,
    hold: @escaping @Sendable (PreemptReason) -> Void,
    receipt: @escaping @Sendable (DesktopActionReceipt, PendingDesktopConfirmation?) -> Void
  ) async throws {
    guard sessionID == nil else { throw VoiceError.invalidPayload }
    sessionID = id
    onHold = hold
    onReceipt = receipt
    monitor?.stop()
    monitor = nil
    mouseEnabled = mouse
    escapeEnabled = escape
    latestObservationID = 0
    state = .running
    listening.withLock { $0 = true }
    if executor is MacDesktopExecutor {
      guard await startMonitor() else { throw VoiceError.disconnected }
    }
  }

  func endSession(id: UUID) {
    guard sessionID == id else { return }
    sessionID = nil
    onHold = nil
    onReceipt = nil
    perception = nil
    (executor as? MacDesktopExecutor)?.setCursorHandler(nil)
    onAnnotation = nil
    monitor?.stop()
    monitor = nil
    _ = humanTakeover(reason: .explicitStop)
  }

  func resumeSession(id: UUID) {
    guard sessionID == id, state == .humanHeld || state == .stopped else { return }
    latestObservationID = 0
    state = .running
    listening.withLock { $0 = true }
  }

  private var mouseEnabled = true
  private var escapeEnabled = true

  private func startMonitor() async -> Bool {
    let session = sessionID
    let mouse = mouseEnabled, escape = escapeEnabled
    let tap = MacPhysicalTakeoverMonitor()
    let ready = await tap.start(
      active: { [weak self] in self?.listening.withLock { $0 } ?? false },
      callback: { [weak self] reason in
        if reason == .humanMouseMove && !mouse { return }
        if reason == .doubleEsc && !escape { return }
        self?.activePermit.withLock { $0?.invalidate() }
        Task(priority: .high) { await self?.takeoverFromMonitor(reason, session: session) }
      })
    guard session == sessionID else { tap.stop(); return false }
    if ready { monitor = tap }
    return ready
  }

  public func status() -> DesktopStatus {
    .init(generation: generation, state: state, latestObservationID: latestObservationID)
  }

  public func receipt(actionID: UUID) -> DesktopActionReceipt? { receipts[actionID] }

  public func recordObservation(_ id: UInt64) {
    guard id > latestObservationID else { return }
    latestObservationID = id
    sequenceDelay?.cancel()
    activePermit.withLock { $0?.invalidate() }
    invalidatePending(.staleObservation)
    if state == .replanning { state = .running }
  }

  private func invalidatePending(_ status: DesktopReceiptStatus) {
    for id in pendingConfirmations.keys {
      if let command = commands[id] { receipts[id] = receipt(command, status) }
    }
    if !pendingConfirmations.isEmpty, sessionID != nil, state == .running || state == .softHeld {
      listening.withLock { $0 = true }
    }
    pendingConfirmations.removeAll()
  }

  @discardableResult public func softHoldForVoice() -> DesktopPreemptEvent? {
    guard state == .running else { return nil }
    let event = preempt(.voiceSoftHold, .softHeld)
    onHold?(.voiceSoftHold)
    return event
  }

  public func resumeFromSoftHold() {
    if state == .softHeld { state = .running }
  }

  public func replanAfterVoiceCorrection() {
    guard state == .softHeld || state == .running else { return }
    _ = preempt(.voiceSoftHold, .replanning)
  }

  @discardableResult public func humanTakeover(reason: PreemptReason) -> DesktopPreemptEvent {
    onAnnotation = nil
    let stop = state == .stopped || reason == .doubleEsc || reason == .explicitStop
    let event = preempt(reason, stop ? .stopped : .humanHeld)
    onHold?(reason)
    return event
  }

  private func preempt(_ reason: PreemptReason, _ next: ArbiterState) -> DesktopPreemptEvent {
    sequenceDelay?.cancel()
    let previous = generation
    state = next
    generation += 1
    activePermit.withLock { $0?.invalidate() }
    if next == .humanHeld || next == .stopped { listening.withLock { $0 = false } }
    let released = executor.releaseAll()
    invalidatePending(.staleGeneration)
    return .init(
      reason: reason, previousGeneration: previous, generation: generation,
      state: state, releasedInputs: released, timestampMs: UInt64(Date().timeIntervalSince1970 * 1000))
  }

  public func resumeFromHumanHold() {
    if state == .humanHeld {
      state = .running
      listening.withLock { $0 = true }
    }
  }

  private func receipt(
    _ c: DesktopCommand, _ status: DesktopReceiptStatus,
    effect: DesktopEffect = .notDispatched, risk: DesktopRiskCategory = .none,
    context: DesktopTargetContext? = nil, start: ContinuousClock.Instant = .now,
    message: String? = nil
  ) -> DesktopActionReceipt {
    let elapsed = start.duration(to: .now).components
    return .init(
      actionID: c.actionID, generation: c.generation, currentGeneration: generation,
      status: status, effect: effect, riskCategory: risk, highlightRect: context?.bounds,
      message: message, durationMs: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
  }

  private func invalid(_ c: DesktopCommand) -> DesktopReceiptStatus? {
    if generation != c.generation { return .staleGeneration }
    if state != .running || Task.isCancelled { return .cancelled }
    if latestObservationID != c.observationID { return .staleObservation }
    return nil
  }

  public func submit(_ command: DesktopCommand, liveContext: DesktopTargetContext? = nil) async -> DesktopActionReceipt
  {
    guard !sequencing else { return receipt(command, .rejected, message: "Desktop busy") }
    return await submitStep(command, liveContext: liveContext)
  }

  private func submitStep(_ command: DesktopCommand, liveContext: DesktopTargetContext?) async -> DesktopActionReceipt {
    if let previous = commands[command.actionID] {
      guard previous == command else { return receipt(command, .rejected, message: "Conflicting action ID") }
      return receipts[command.actionID] ?? receipt(command, .rejected, message: "Action in progress")
    }
    guard inFlight == nil, pendingConfirmations.isEmpty else { return receipt(command, .rejected, message: "Desktop busy") }
    commands[command.actionID] = command
    return await perform(command, liveContext, approval: nil)
  }

  public func submitSequence(_ sequence: DesktopActionSequence,
    contextProvider: @Sendable (DesktopCommand) async -> DesktopTargetContext?
  ) async -> DesktopSequenceReceipt {
    let start = ContinuousClock.now
    var results: [DesktopActionReceipt] = []
    func finish(_ reason: DesktopReceiptStatus?) -> DesktopSequenceReceipt {
      let elapsed = start.duration(to: .now).components
      return .init(sequenceID: sequence.sequenceID, completedSteps: results.count { $0.status == .executed },
        totalSteps: sequence.steps.count, stoppedEarlyReason: reason, stepReceipts: results,
        totalDurationMs: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
    }
    guard !sequencing, inFlight == nil, pendingConfirmations.isEmpty else { return finish(.rejected) }
    sequencing = true
    defer { sequencing = false; sequenceDelay = nil }
    for (index, step) in sequence.steps.enumerated() {
      guard sequence.generation == step.generation else { return finish(.staleGeneration) }
      guard sequence.observationID == step.observationID else { return finish(.staleObservation) }
      if let failure = invalid(step) { return finish(failure) }
      if index > 0, sequence.interStepDelayMs > 0 {
        let delay = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(sequence.interStepDelayMs)) }
        sequenceDelay = delay
        await withTaskCancellationHandler { await delay.value } onCancel: { delay.cancel() }
        sequenceDelay = nil
        if let failure = invalid(step) { return finish(failure) }
      }
      let context = await contextProvider(step)
      if let failure = invalid(step) { return finish(failure) }
      let result = await submitStep(step, liveContext: context)
      results.append(result)
      guard result.status == .executed else { return finish(result.status) }
    }
    return finish(nil)
  }

  public func resolveConfirmation(
    actionID: UUID, approved: Bool,
    liveContext: DesktopTargetContext?
  ) async -> DesktopActionReceipt {
    guard let c = commands[actionID] else {
      return .init(
        actionID: actionID, generation: generation, currentGeneration: generation,
        status: .rejected, effect: .notDispatched, riskCategory: .none, durationMs: 0)
    }
    guard inFlight == nil else { return receipt(c, .rejected, message: "Desktop busy") }
    guard let pending = pendingConfirmations.removeValue(forKey: actionID) else {
      return receipts[actionID] ?? receipt(c, .rejected)
    }
    if sessionID != nil { listening.withLock { $0 = true } }
    if !approved {
      let result = receipt(c, .cancelled, risk: pending.riskCategory)
      receipts[actionID] = result
      return result
    }
    receipts[actionID] = nil
    return await perform(c, liveContext, approval: pending)
  }

  private func perform(
    _ c: DesktopCommand, _ supplied: DesktopTargetContext?,
    approval: PendingDesktopConfirmation?
  ) async -> DesktopActionReceipt {
    let start = ContinuousClock.now
    let id = c.actionID
    inFlight = id
    let token = DesktopDispatchPermit(mode: controlMode)
    activePermit.withLock { $0 = token }
    defer {
      token.invalidate()
      activePermit.withLock { $0 = nil }
      inFlight = nil
    }
    func finish(
      _ status: DesktopReceiptStatus, _ effect: DesktopEffect = .notDispatched,
      _ risk: DesktopRiskCategory = .none, _ context: DesktopTargetContext? = nil, message: String? = nil
    ) -> DesktopActionReceipt {
      let result = receipt(c, status, effect: effect, risk: risk, context: context, start: start, message: message)
      receipts[id] = result
      onReceipt?(result, pendingConfirmations[id])
      return result
    }
    if let failure = invalid(c) { return finish(failure) }
    if controlMode == .guideOnly { return finish(.rejected, message: "guide_only_mode") }
    if controlMode == .backgroundOnly && !c.kind.supportsBackgroundAX && c.kind != .openApp {
      return finish(.rejected, message: "background_only_forbids_pointer")
    }
    if executor is MacDesktopExecutor {
      listening.withLock { $0 = true }
      if monitor == nil {
        let ready = await startMonitor()
        if let failure = invalid(c) { return finish(failure) }
        guard ready else {
          _ = humanTakeover(reason: .permissionRevoked)
          return finish(.riskBlocked)
        }
      }
    }
    let target: DesktopTargetContext?
    if let supplied {
      target = supplied
    } else {
      if let failure = invalid(c) { return finish(failure) }
      if let mac = executor as? MacDesktopExecutor {
        target = await mac.target(for: c, mode: controlMode)
      } else {
        target = await executor.target(for: c)
      }
      if let failure = invalid(c) { return finish(failure) }
    }
    guard let target else { return finish(.staleObservation) }
    let fingerprint = MacSafetyGuard.targetFingerprint(target)
    if let approval,
      !MacSafetyGuard.verifyStillMatches(
        pending: approval, currentLabel: target.label,
        currentFingerprint: fingerprint)
    {
      return finish(.staleObservation)
    }
    let risk = MacSafetyGuard.classify(c, context: target)
    switch risk.decision {
    case .block:
      _ = humanTakeover(reason: .humanClickOrKey)
      return finish(.riskBlocked, .notDispatched, risk.category)
    case .confirm where approval == nil:
      if sessionID != nil { listening.withLock { $0 = false } }
      pendingConfirmations[id] = .init(
        actionID: id, generation: generation, riskCategory: risk.category,
        targetLabel: target.label, summary: c.summary ?? c.kind.rawValue, targetFingerprint: fingerprint,
        amountOrRecipient: risk.amountOrRecipient, expiresAt: Date().addingTimeInterval(30))
      return finish(.confirmationRequired, .notDispatched, risk.category, target)
    default: break
    }
    if let failure = invalid(c) { return finish(failure) }
    guard token.isValid else { return finish(.cancelled) }
    let result = await executor.execute(c, context: target, permit: token)
    if result == .executed || result == .outcomeUnknown { await perception?.notifyActionDispatched() }
    if let failure = invalid(c) {
      return finish(
        failure, result == .executed || result == .outcomeUnknown ? .unknown : .notDispatched,
        risk.category, target)
    }
    return finish(
      result, result == .executed ? .dispatched : result == .outcomeUnknown ? .unknown : .notDispatched,
      risk.category, target)
  }

  private func takeoverFromMonitor(_ reason: PreemptReason, session: UUID?) {
    guard session == sessionID else { return }
    if reason == .permissionRevoked { monitor?.stop(); monitor = nil }
    guard state != .stopped, state != .humanHeld || reason == .doubleEsc else { return }
    _ = humanTakeover(reason: reason)
  }
}

/// The perception adapter returns a JSON observation carrying its own monotonic observationID.
public typealias DesktopObserveHandler = @Sendable () async throws -> String

extension MacExecutionArbiter {
  public func control(_ action: DesktopControlAction, observe: DesktopObserveHandler?) async -> BotControlResponse {
    func json(_ value: some Encodable) throws -> BotControlResponse {
      .init(output: String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
    do {
      switch action {
      case .status: return try json(status())
      case .observe:
        guard state != .humanHeld, state != .stopped, pendingConfirmations.isEmpty else {
          return .init(exitCode: 1, error: "Desktop paused")
        }
        guard let observe else { return .init(exitCode: 1, error: "Desktop perception unavailable") }
        let before = status()
        let output = try await observe()
        struct Header: Decodable { let observationID: UInt64 }
        let header = try JSONDecoder().decode(Header.self, from: Data(output.utf8))
        guard before == status(), header.observationID > latestObservationID || (state == .running && header.observationID == latestObservationID && latestObservationID > 0) else {
          return .init(exitCode: 1, error: "Stale observation")
        }
        recordObservation(header.observationID)
        return .init(output: output)
      case .act(let command):
        guard observe != nil, latestObservationID > 0 else {
          return .init(exitCode: 1, error: "Observe the desktop first")
        }
        return try json(await submit(command))
      case .hold(let reason):
        let reason = reason.flatMap(PreemptReason.init(rawValue:)) ?? .humanClickOrKey
        if reason == .voiceSoftHold { _ = softHoldForVoice() } else { _ = humanTakeover(reason: reason) }
        return try json(status())
      case .resume(let expected):
        guard expected == generation, state == .softHeld || state == .humanHeld else {
          return .init(exitCode: 1, error: "Stale generation or desktop cannot resume")
        }
        if state == .softHeld { resumeFromSoftHold() } else { resumeFromHumanHold() }
        return try json(status())
      case .receipt(let id):
        guard let value = receipt(actionID: id) else { return .init(exitCode: 1, error: "Unknown action") }
        return try json(value)
      }
    } catch { return .init(exitCode: 1, error: error.localizedDescription) }
  }
}
