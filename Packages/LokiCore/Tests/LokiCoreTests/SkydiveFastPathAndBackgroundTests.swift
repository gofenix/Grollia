import ApplicationServices
import Foundation
import Synchronization
import Testing

@testable import LokiCore

private final class FakeAX: BackgroundAXProviding, BackgroundAXTarget, Sendable {
  let context = DesktopTargetContext(label: "Next", identity: "42:1")
  let calls = Mutex<[String]>([])
  let value = Mutex("")
  let mismatch = Mutex(false)

  func resolve(_ command: DesktopCommand) -> (any BackgroundAXTarget)? {
    guard command.targetPID == 42 else { return nil }
    return self
  }

  func perform(_ action: String) -> AXError {
    calls.withLock { $0.append(action) }
    return .success
  }

  func setValue(_ text: String) -> AXError {
    value.withLock { $0 = text }
    return .success
  }

  func readValue() -> String? {
    mismatch.withLock { $0 } ? nil : value.withLock { $0 }
  }
}

private actor SequenceRecorder: DesktopActionExecuting {
  var calls = 0
  private var interrupt: (@Sendable () async -> Void)?

  func onSecond(_ callback: @escaping @Sendable () async -> Void) { interrupt = callback }

  func execute(_ command: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit
  ) async -> DesktopReceiptStatus {
    calls += 1
    if calls == 2 { await interrupt?() }
    return permit.isValid ? .executed : .cancelled
  }
}

struct SkydiveFastPathAndBackgroundTests {
  @Test func routing() throws {
    let router = SkydiveFastPathRouter(generation: 7, observationID: 9)
    for (phrase, name) in [("打开浏览器", "Safari"), ("切换到终端", "Terminal"), ("回到 飞书", "Lark"),
      ("Switch to VS Code.", "Visual Studio Code"), ("open Chrome", "Google Chrome"), ("切到设置", "System Settings")] {
      guard case .desktopCommand(let command) = router.match(transcript: phrase) else {
        Issue.record("Missing alias \(phrase)")
        continue
      }
      #expect(command.appName == name)
      #expect(command.generation == 7 && command.observationID == 9)
      #expect(router.match(transcript: phrase, isPartial: true) == nil)
    }
    for phrase in ["删除", "发送", "打开微信支付", "关闭窗口", "退出", "open Slack and send", "open Terminal; delete"] {
      #expect(router.match(transcript: phrase) == nil)
    }
    for phrase in ["停", "别动", "STOP!"] {
      #expect(router.match(transcript: phrase, isPartial: true) == .preempt(.explicitStop))
    }
    for phrase in ["停止", "halt", "别动我鼠标", "continue", "undo", "静音", "scroll down"] {
      #expect(router.match(transcript: phrase, isPartial: true) == nil)
      #expect(router.match(transcript: phrase) != nil)
    }
    #expect(router.match(transcript: "别动我鼠标") == .setControlMode(.backgroundOnly))
    #expect(router.match(transcript: "guide mode") == .setControlMode(.guideOnly))
    #expect(router.match(transcript: "取消静音") == .toggleMute(false))
  }

  @Test func benchmark() {
    let phrases = ["切换到终端", "open Chrome", "stop", "scroll down", "previous tab", "支付", "静音", "刷新"]
    var samples: [UInt64] = []
    var hits = 0
    for i in 0..<1000 {
      let start = DispatchTime.now().uptimeNanoseconds
      let result = SkydiveFastPathRouter.match(transcript: phrases[i % phrases.count])
      samples.append(DispatchTime.now().uptimeNanoseconds - start)
      if result != nil { hits += 1 }
    }
    #expect(hits == 875)
    samples.sort()
    print("Skydive 1000 matches p50=\(samples[499])ns p95=\(samples[949])ns max=\(samples[999])ns")
    #expect(samples[949] < 1_000_000)
  }

  @Test func modesAndReadback() async {
    let fake = FakeAX()
    let annotations = Mutex<[DesktopAnnotation]>([])
    let background = BackgroundAXExecutor(provider: fake)
    let arbiter = MacExecutionArbiter(executor: background, onAnnotation: { item in
      annotations.withLock { $0.append(item) }
    })
    func command(_ kind: DesktopActionKind) -> DesktopCommand {
      .init(generation: 1, observationID: 0, kind: kind, expectedLabel: "Next", text: "hello",
        scrollDeltaY: -50, targetPID: 42)
    }
    await arbiter.setControlMode(.guideOnly)
    for kind in [DesktopActionKind.pointerClick, .typeText, .axClick, .openApp] {
      let result = await arbiter.submit(command(kind))
      #expect(result.status == .rejected && result.message == "guide_only_mode")
    }
    let item = DesktopAnnotation(rect: [1, 2, 3, 4], label: "Next")
    await arbiter.emitAnnotation(item)
    #expect(annotations.withLock { $0 } == [item])
    await arbiter.setControlMode(.backgroundOnly)
    for kind in [DesktopActionKind.pointerClick, .pointerScroll, .typeText, .keyCombo, .axFocus] {
      let result = await arbiter.submit(command(kind))
      #expect(result.status == .rejected && result.message == "background_only_forbids_pointer")
    }
    for kind in [DesktopActionKind.axClick, .axSetText, .axScroll, .axShowMenu] {
      #expect(await arbiter.submit(command(kind)).status == .executed)
    }
    #expect(fake.calls.withLock { $0 } == ["AXPress", "AXScrollDownByPage", "AXShowMenu"])
    #expect(fake.readValue() == "hello")
    fake.mismatch.withLock { $0 = true }
    #expect(await arbiter.submit(command(.axSetText)).status == .outcomeUnknown)
    let mac = MacDesktopExecutor(onCursorGlide: { _ in Issue.record("Unexpected pointer motion") },
      background: background)
    #expect(await mac.execute(command(.axClick), context: fake.context, permit: .init()) == .executed)
    await arbiter.humanTakeover(reason: .humanMouseMove)
    await arbiter.resumeFromHumanHold()
    await arbiter.emitAnnotation(item)
    #expect(annotations.withLock { $0.count } == 1)
  }

  private func sequence(delay: Int = 0) -> DesktopActionSequence {
    .init(generation: 1, observationID: 0, steps: (0..<5).map { _ in
      .init(generation: 1, observationID: 0, kind: .axClick)
    }, interStepDelayMs: delay)
  }

  @Test func successfulSequence() async {
    let recorder = SequenceRecorder()
    let arbiter = MacExecutionArbiter(executor: recorder)
    let result = await arbiter.submitSequence(sequence(delay: 1)) { _ in .init(label: "Next") }
    #expect(result.completedSteps == 5 && result.stoppedEarlyReason == nil)
    #expect(await recorder.calls == 5)
  }

  @Test func interruptedSequence() async {
    let recorder = SequenceRecorder()
    let arbiter = MacExecutionArbiter(executor: recorder)
    await recorder.onSecond { [weak arbiter] in _ = await arbiter?.softHoldForVoice() }
    let result = await arbiter.submitSequence(sequence()) { _ in .init(label: "Next") }
    #expect(result.stoppedEarlyReason == .staleGeneration)
    #expect(result.completedSteps == 1 && result.stepReceipts.count == 2)
    #expect(await recorder.calls == 2)
  }

  @Test func sequenceRechecksRisk() async {
    let recorder = SequenceRecorder()
    let arbiter = MacExecutionArbiter(executor: recorder)
    let steps = sequence()
    let result = await arbiter.submitSequence(steps) { step in
      .init(label: step == steps.steps[1] ? "Delete" : "Next")
    }
    #expect(result.stoppedEarlyReason == .confirmationRequired)
    #expect(await recorder.calls == 1)
  }

  @Test func takeoverBetweenSteps() async {
    let recorder = SequenceRecorder()
    let arbiter = MacExecutionArbiter(executor: recorder)
    let steps = sequence(delay: 500)
    let task = Task {
      await arbiter.submitSequence(steps) { _ in .init(label: "Next") }
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await arbiter.receipt(actionID: steps.steps[0].actionID) == nil, ContinuousClock.now < deadline {
      await Task.yield()
    }
    await arbiter.humanTakeover(reason: .humanMouseMove)
    let result = await task.value
    #expect(result.stoppedEarlyReason == .staleGeneration)
    #expect(result.completedSteps == 1)
    #expect(await recorder.calls == 1)
  }

  @Test func sequenceDelayDecoding() throws {
    let encoded = try JSONEncoder().encode(sequence(delay: 35))
    let text = String(decoding: encoded, as: UTF8.self)
    for (input, expected) in [(-1, 0), (600, 500)] {
      let changed = text.replacingOccurrences(of: "\"interStepDelayMs\":35", with: "\"interStepDelayMs\":\(input)")
      let decoded = try JSONDecoder().decode(DesktopActionSequence.self, from: Data(changed.utf8))
      #expect(decoded.interStepDelayMs == expected)
    }
  }

  @Test func glideRevocation() async {
    let permit = DesktopDispatchPermit()
    let points = Mutex<[CGPoint]>([])
    let glide = DesktopCursorGlide(from: .zero, to: .init(x: 150, y: 0), actionLabel: "Next",
      isClick: true, durationMs: 120)
    let completed = await MacDesktopExecutor.glide(glide, permit: permit) { point in
      points.withLock { $0.append(point) }
      permit.invalidate()
      return true
    }
    #expect(!completed)
    #expect(points.withLock { $0.count } == 1)
  }
}
