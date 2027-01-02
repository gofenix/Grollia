import Synchronization
import Foundation
import Testing

@testable import LokiCore

private actor RecordingDesktop: DesktopActionExecuting {
  var calls = 0
  var paused = false
  var waiting: CheckedContinuation<Void, Never>?
  func pause() { paused = true }
  func resume() {
    waiting?.resume()
    waiting = nil
  }
  func target(for command: DesktopCommand) async -> DesktopTargetContext? { .init(label: "Next") }
  func execute(
    _ command: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit
  ) async -> DesktopReceiptStatus {
    if paused { await withCheckedContinuation { waiting = $0 } }
    guard permit.isValid else { return .cancelled }
    calls += 1
    return .executed
  }
}

struct SkydiveExecutionTests {
  private func command(_ generation: UInt64 = 1, label: String? = nil) -> DesktopCommand {
    .init(generation: generation, observationID: 0, kind: .pointerClick, expectedLabel: label)
  }

  @Test func holdsAndCorrections() async throws {
    let a = MacExecutionArbiter(executor: RecordingDesktop())
    let event = try #require(await a.softHoldForVoice())
    #expect(event.generation == 2 && event.state == .softHeld)
    #expect(await a.submit(command(2)).status == .cancelled)
    await a.resumeFromSoftHold()
    #expect(await a.submit(command(2)).status == .executed)
    await a.softHoldForVoice()
    await a.replanAfterVoiceCorrection()
    #expect(await a.state == .replanning)
    #expect(await a.submit(command(3)).status == .staleGeneration)
    await a.recordObservation(1)
    #expect(await a.state == .running)
    #expect(await a.submit(command(4)).status == .staleObservation)
    await a.humanTakeover(reason: .humanMouseMove)
    await a.resumeFromSoftHold()
    try await Task.sleep(for: .milliseconds(20))
    #expect(await a.state == .humanHeld)
    #expect(await a.submit(command(4)).status == .staleGeneration)
    await a.resumeFromHumanHold()
    #expect(await a.state == .running)
    await a.humanTakeover(reason: .doubleEsc)
    await a.resumeFromHumanHold()
    #expect(await a.state == .stopped)
  }

  @Test func replayAndConflict() async {
    let executor = RecordingDesktop()
    let a = MacExecutionArbiter(executor: executor)
    let c = command()
    let first = await a.submit(c)
    #expect(first.status == .executed)
    #expect(await a.submit(c) == first)
    let conflict = DesktopCommand(actionID: c.actionID, generation: 1, observationID: 0, kind: .axFocus)
    #expect(await a.submit(conflict).status == .rejected)
    #expect(await executor.calls == 1)
  }

  @Test func preemptDuringDispatch() async {
    let executor = RecordingDesktop()
    await executor.pause()
    let a = MacExecutionArbiter(executor: executor)
    let task = Task { await a.submit(command()) }
    while await executor.waiting == nil { await Task.yield() }
    #expect(await a.submit(command()).status == .rejected)
    await a.humanTakeover(reason: .humanClickOrKey)
    await executor.resume()
    #expect(await task.value.status == .staleGeneration)
    #expect(await executor.calls == 0)
  }

  @Test func risk() async {
    for label in ["讨论删除方案", "发送时间", "Pay", "Password", "sudo", "OTP"] {
      #expect(MacSafetyGuard.classify(command(), context: .init(label: label)).decision == .allow)
    }
    func risky(_ risk: String) -> DesktopCommand {
      .init(generation: 1, observationID: 0, kind: .pointerClick, declaredRisk: risk)
    }
    for risk in ["confirm", "money", "delete", "send", "unknown"] {
      #expect(MacSafetyGuard.classify(risky(risk), context: nil).decision == .confirm)
    }
    #expect(MacSafetyGuard.classify(risky("  "), context: nil).decision == .allow)
    #expect(AXTargetInspector.isProtected(roles: ["AXButton"], bundleID: "com.apple.SecurityAgent"))
    #expect(!AXTargetInspector.isProtected(roles: ["AXButton"], bundleID: "com.example.chat"))
    let secure = DesktopTargetContext(label: "Input",
      isProtected: AXTargetInspector.isProtected(roles: ["AXTextField", "AXSecureTextField"], bundleID: nil))
    #expect(MacSafetyGuard.classify(command(), context: secure).decision == .block)
    #expect(MacSafetyGuard.classify(risky("confirm"), context: secure).decision == .block)
    let executor = RecordingDesktop()
    let a = MacExecutionArbiter(executor: executor)
    let c = risky("money")
    let original = DesktopTargetContext(label: "确认订单", containerContext: "¥99")
    #expect(await a.submit(c, liveContext: original).status == .confirmationRequired)
    let pending = await a.pendingConfirmations[c.actionID]
    #expect(pending?.riskCategory == .money)
    let changed = DesktopTargetContext(label: "确认订单", containerContext: "¥199")
    #expect(
      await a.resolveConfirmation(actionID: c.actionID, approved: true, liveContext: changed).status
        == .staleObservation)
    #expect(await executor.calls == 0)
    let next = risky("confirm")
    _ = await a.submit(next, liveContext: original)
    #expect(
      await a.resolveConfirmation(actionID: next.actionID, approved: true, liveContext: original).status == .executed)
    #expect(await executor.calls == 1)
  }

  @Test func physicalTakeover() {
    var p = InputTakeoverPolicy()
    let move = InputTakeoverPolicy.Input.move(dx: 4, dy: 0)
    #expect(p.process(.click, at: 0, source: MacSyntheticEventTag) == nil)
    #expect(p.process(move, at: 1) == nil)
    #expect(p.process(move, at: 500) == nil)
    #expect(p.process(move, at: 600) == nil)
    #expect(p.process(move, at: 750) == .humanMouseMove)
    for i in 1...4 { #expect(p.process(.move(dx: 1, dy: 0), at: 1000 + UInt64(i)) == nil) }
    #expect(p.process(.keyDown(53), at: 1100) == .humanClickOrKey)
    #expect(p.process(.keyDown(53), at: 1110) == nil)
    #expect(p.process(.keyDown(53), at: 1800) == .humanClickOrKey)
    #expect(p.process(.keyDown(53), at: 2300, active: false) == .doubleEsc)
    #expect(p.process(.keyDown(53), at: 2400, source: MacSyntheticEventTag) == nil)
    #expect(p.process(.keyDown(53), at: 2450) == nil)
  }

  @Test func unicodeChunksAndCancellation() {
    let text = String(repeating: "中", count: 15) + "🐈你好👩🏽‍💻" + String(repeating: "字", count: 40)
    var output = ""
    let complete = MacDesktopExecutor.forEachUnicodeChunk(text) { chunk in
      #expect(chunk.count <= 16)
      output += String(decoding: chunk, as: UTF16.self)
      return true
    }
    #expect(complete && output == text)
    var count = 0
    let cancelled = MacDesktopExecutor.forEachUnicodeChunk(text) { _ in
      count += 1
      return count < 2
    }
    #expect(!cancelled && count == 2)
  }

  @Test func ansiKeyPositions() {
    #expect(MacDesktopExecutor.keys["n"] == 45)
    #expect(MacDesktopExecutor.keys["m"] == 46)
    #expect(MacDesktopExecutor.keys["."] == 47)
    #expect(MacDesktopExecutor.keys[","] == 43)
  }

  @Test func releaseOnce() {
    let tracker = MacInputHoldTracker()
    tracker.down(.modifier(55))
    tracker.down(.mouse(0))
    tracker.down(.key(12))
    var events: [MacInputHoldTracker.Input] = []
    let released = tracker.releaseAll { events.append($0) }
    #expect(released.count == 3)
    #expect(tracker.releaseAll { events.append($0) }.isEmpty)
    #expect(events == [.key(12), .mouse(0), .modifier(55)])
  }

  @concurrent private func run(
    _ url: URL, _ env: [String: String], _ args: [String],
    input: Data?
  ) async throws -> Data {
    let process = Process()
    let pipe = Pipe()
    let stdin = Pipe()
    process.executableURL = url
    process.environment = env.merging(["PATH": "/usr/bin:/bin"]) { value, _ in value }
    process.arguments = ["desktop"] + args
    process.standardOutput = pipe
    process.standardInput = stdin
    try process.run()
    if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
    try stdin.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return data
  }

  @MainActor @Test func socketCommands() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = MacExecutionArbiter(executor: RecordingDesktop())
    let annotations = Mutex<[DesktopAnnotation]>([])
    await a.setOnAnnotation { mark in annotations.withLock { $0.append(mark) } }
    let bridge = try LokiControlBridge(baseDirectory: root) { _, action in
      guard case .desktop(let desktop) = action else { return .init(exitCode: 1) }
      return await a.control(desktop) { #"{"observationID":42}"# }
    }
    defer { bridge.shutdown() }
    let env = bridge.environment(for: bridge.register(.init(botID: UUID(), threadID: UUID())))
    func cli<T: Decodable>(_ type: T.Type, _ args: [String], input: Data? = nil) async throws -> T {
      let data = try await run(bridge.executableURL, env, args, input: input)
      return try JSONDecoder().decode(type, from: data)
    }
    let input = Data(#"{"rect":[1,2,3,4],"label":"Next","style":"spotlight"}"#.utf8)
    let ack = try await cli([String: Bool].self, ["annotate", "--stdin"], input: input)
    #expect(ack["ok"] == true)
    #expect(annotations.withLock { $0.first?.style } == .spotlight)
    let status = try await cli(DesktopStatus.self, ["status", "--json"])
    let obs = try await cli([String: Int].self, ["observe", "--json"])
    #expect(obs["observationID"] == 42)
    let c = DesktopCommand(generation: status.generation, observationID: 42, kind: .typeText, text: "你好🐈")
    let result = try await cli(DesktopActionReceipt.self, ["act", "--stdin"], input: JSONEncoder().encode(c))
    #expect(result.status == .executed)
    let replay = try await cli(DesktopActionReceipt.self, ["receipt", "--action", c.actionID.uuidString])
    #expect(result == replay)
    let held = try await cli(DesktopStatus.self, ["hold", "--reason", "manual"])
    #expect(held.state == .humanHeld)
    let resumed = try await cli(DesktopStatus.self, ["resume", "--generation", String(held.generation)])
    #expect(resumed.state == .running)
  }
}
