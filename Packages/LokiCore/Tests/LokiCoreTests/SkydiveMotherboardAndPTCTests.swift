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

struct SkydiveMotherboardAndPTCTests {
  @Test func tapDecodesPhysicalEvents() throws {
    let reasons = Mutex<[PreemptReason]>([])
    let listener = MacPhysicalTakeoverMonitor.Listener({ true }) { reason in reasons.withLock { $0.append(reason) } }
    let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
    event.setIntegerValueField(.mouseEventDeltaX, value: 5)
    for ms in 1...3 {
      event.timestamp = UInt64(ms) * 1_000_000
      listener.handle(.mouseMoved, event)
    }
    let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
    for ms in [100, 200] {
      key.timestamp = UInt64(ms) * 1_000_000
      listener.handle(.keyDown, key)
    }
    let observed = reasons.withLock { $0 }
    #expect(observed == [.humanMouseMove, .humanClickOrKey, .doubleEsc])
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
