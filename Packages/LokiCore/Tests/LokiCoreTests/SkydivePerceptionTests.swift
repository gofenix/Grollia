import CoreVideo
import Foundation
import ImageIO
import Testing

@testable import LokiCore

struct SkydivePerceptionTests {
  @Test func tileMasksAndBounds() throws {
    var data = Data(count: 160 * 100 * 4)
    let overlay = CGRect(x: 0.125, y: 0.2, width: 0.125, height: 0.1)
    var differ = ScreenTileDiffer(excludedNormalizedRects: [ScreenTileDiffer.menuBar, overlay])
    func compare() throws -> TileDiffResult {
      try #require(data.withUnsafeBytes { differ.compare($0, width: 160, height: 100, bytesPerRow: 640) })
    }
    let first = try compare()
    #expect(first.hasMeaningfulChange)
    let same = try compare()
    #expect(!same.hasMeaningfulChange)
    #expect(same.changedNormalizedRect == nil)
    data[4 * (160 * 2 + 2)] = 255
    data[4 * (160 * 23 + 24)] = 255
    let ignored = try compare()
    #expect(!ignored.hasMeaningfulChange)
    #expect(ignored.frameHash == first.frameHash)
    data[4 * (160 * 55 + 81)] = 255
    data[4 * (160 * 99 + 99)] = 255
    let changed = try compare()
    #expect(changed.hasMeaningfulChange)
    #expect(changed.changedTileCount == 2)
    #expect(changed.changeRatio == 2.0 / 160)
    #expect(changed.changedNormalizedRect == CGRect(x: 0.5, y: 0.5, width: 0.125, height: 0.5))
    #expect(changed.frameHash != first.frameHash)
    differ.excludedNormalizedRects = [ScreenTileDiffer.menuBar, overlay.offsetBy(dx: 0.25, dy: 0)]
    #expect(try !compare().hasMeaningfulChange)
    differ.excludedNormalizedRects = [ScreenTileDiffer.menuBar, overlay]
    data[4 * (160 * 55 + 81)] = 0
    #expect(try compare().changedTileCount == 1)
    #expect(data.withUnsafeBytes { differ.compare($0, width: 160, height: 100, bytesPerRow: 1) } == nil)
  }

  @Test func redactionAndWrappers() {
    let text = AXRawNode(role: "AXStaticText", value: "Welcome")
    let field = AXRawNode(role: "AXTextField", subrole: "AXSecureTextField", title: "Login",
                          value: "secret", bounds: [1, 2, 3, 4], editable: true, focused: true,
                          children: [.init(role: "AXStaticText", value: "secret")])
    let tree = AXRawNode(role: "AXGroup", children: [
      .init(role: "AXGroup", children: [text, field]),
      .init(role: "AXTextField", title: "OTP", value: "1234"),
      .init(role: "AXSecureTextField", value: "secret"),
      .init(role: "AXTextField", value: "secret", hint: "Password"),
      .init(role: "AXButton", title: "OK", clickable: true)])
    let snapshot = MacAXObserverSnapshotter.prune(tree)
    #expect(snapshot.nodes.map(\.id) == ["n1", "n2", "n3", "n4", "n5", "n6"])
    #expect(snapshot.nodes.first?.value == "Welcome")
    #expect(snapshot.nodes[1].bounds == [1, 2, 3, 4])
    #expect(snapshot.nodes[1...4].allSatisfy { $0.secureRedacted && $0.value == "[REDACTED]" })
    #expect(snapshot.nodes.last?.clickable == true)
    #expect(!snapshot.truncated)
  }

  @Test func traversalLimits() {
    let button = AXRawNode(role: "AXButton", clickable: true)
    let full = MacAXObserverSnapshotter.prune(.init(role: "AXGroup",
      children: Array(repeating: button, count: 121)))
    #expect(full.nodes.count == 120)
    #expect(full.truncated)
    let wide = MacAXObserverSnapshotter.prune(.init(role: "AXGroup",
      children: Array(repeating: .init(role: "AXGroup"), count: 1499) + [button]))
    #expect(wide.nodes.isEmpty && wide.truncated)
    var deep = button
    for _ in 0..<33 { deep = .init(role: "AXGroup", children: [deep]) }
    let result = MacAXObserverSnapshotter.prune(deep)
    #expect(result.nodes.isEmpty && result.truncated)
  }

  @Test func stalledAXRead() async {
    let reader = MacAXObserverSnapshotter()
    let result = await reader.boundedRead(timeout: .milliseconds(10)) {
      Thread.sleep(forTimeInterval: 0.4)
      return AXSnapshot(available: true)
    }
    #expect(result.truncated && !result.available)
    let second = await reader.boundedRead { AXSnapshot(available: true) }
    #expect(!second.available)
  }

  @Test func changeDrivenObservations() async throws {
    let source = MockFrames()
    let (events, ticks) = AsyncStream<AXChangeSignal>.makeStream()
    let perception = MacScreenPerception(source: source, readAX: {
      var snapshot = MacAXObserverSnapshotter.prune(.init(role: "AXGroup", children: [
        .init(role: "AXButton", title: "Submit", clickable: true),
        .init(role: "AXTextField", title: "Password", value: "secret", focused: true)]))
      snapshot.app = "Editor"
      return snapshot
    }, changes: { events })
    let observations = await perception.observations()
    let history = History()
    let collect = Task {
      for await item in observations { await history.append(item) }
    }
    await perception.start()
    let frame = try makeFrame()
    await source.send(frame)
    let first = try await history.wait(1)
    #expect(first.observationID == 1)
    #expect(first.scaleFactor == 2)
    let summary = first.compactTextSummary(maxNodes: 1)
    #expect(summary.contains("Editor") && summary.contains("n2 AXTextField Password [REDACTED]"))
    #expect(!summary.contains("secret") && !summary.contains("Submit") && summary.contains("truncated"))
    #expect(try dimension(first.jpegFrame) == 1280)
    await source.send(frame)
    try await Task.sleep(for: .milliseconds(100))
    #expect(await history.count == 1)
    ticks.yield(.focus)
    let focus = try await history.wait(2)
    #expect(focus.jpegFrame == nil && focus.observationID == 2)
    let refreshed = await perception.refreshAfterAction()
    #expect(try await history.wait(3) == refreshed)
    #expect(refreshed.observationID == 3)
    let cropped = await perception.captureNow(cropRect: CGRect(x: 0, y: 0, width: 0.25, height: 0.5))
    #expect(cropped.observationID == 4)
    #expect(try dimension(cropped.croppedJpegFrame) == 400)
    #expect(try await history.wait(4) == cropped)
    await perception.setExcludedWindowIDs([17, 25])
    #expect(await source.ids == [17, 25])
    ticks.yield(.window)
    let cleared = try await history.wait(5)
    #expect(cleared.screenHash.isEmpty && cleared.jpegFrame == nil)
    await perception.stop()
    await collect.value
  }

  @Test func unavailableSources() async {
    let perception = MacScreenPerception(source: MockFrames(unavailable: true), readAX: { .init() },
                                         changes: { AsyncStream { $0.finish() } })
    let observation = await perception.captureNow()
    #expect(observation.jpegFrame == nil && !observation.axAvailable)
    #expect(observation.compactTextSummary().contains("AX unavailable"))
    await perception.stop()
  }

  @Test func warmCacheAndScopeIsolation() async throws {
    let source = MockFrames(unavailable: true)
    let perception = MacScreenPerception(source: source, readAX: {
      AXSnapshot(app: "Other", bundle: "other", window: "Private", available: true)
    }, changes: { AsyncStream { $0.finish() } })
    let stream = await perception.observations()
    let first = await perception.fastObserve()
    let start = ContinuousClock.now
    var warm = first
    for _ in 0..<100 { warm = await perception.fastObserve(maxAgeMs: 150) }
    let elapsed = (ContinuousClock.now - start) / 100
    print("Mean warm observation hit (100 reads): \(elapsed)")
    #expect(elapsed < .milliseconds(5))
    #expect(warm == first)
    #expect(await perception.metrics.warmCacheHits == 100)
    let fresh = await perception.fastObserve(maxAgeMs: 0)
    #expect(fresh.observationID > warm.observationID)
    let requested = await perception.fastObserve(includeJPEG: true)
    #expect(requested.observationID > fresh.observationID)
    await perception.setScopedBundleID("com.apple.Notes")
    let scoped = await perception.fastObserve()
    #expect(await stream.first(where: { _ in true }) == scoped)
    #expect(await perception.metrics.warmCacheHits == 100)
    #expect(scoped.scopedBundleID == "com.apple.Notes")
    #expect(scoped.observationID > requested.observationID)
    #expect(scoped.windowTitle.isEmpty && scoped.frontmostBundleID.isEmpty && !scoped.axAvailable)
    #expect(scoped.jpegFrame == nil)
    #expect(await source.scope == "com.apple.Notes")
    await perception.stop()
  }

  @Test func burstStaticSuppressionAndSparseCrop() async throws {
    let source = MockFrames()
    let perception = MacScreenPerception(source: source, readAX: {
      MacAXObserverSnapshotter.prune(.init(role: "AXWebArea", title: "Canvas"))
    }, changes: { AsyncStream { $0.finish() } })
    let stream = await perception.observations()
    await perception.start()
    let frame = try makeFrame()
    await perception.notifyActionDispatched()
    for _ in 0..<50 { await source.send(frame) }
    let deadline = ContinuousClock.now + .seconds(4)
    while await perception.metrics.framesEvaluated < 50 && .now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    let first = try #require(await stream.first(where: { _ in true }))
    #expect(first.isBurstFrame && first.needsVisionFallback)
    #expect(try dimension(first.croppedJpegFrame) == 1024)
    let metrics = await perception.metrics
    #expect(metrics.framesEvaluated == 50 && metrics.framesSuppressedStatic == 49)
    #expect(metrics.framesEmitted == 1 && metrics.burstFramesEmitted == 1)
    #expect(await source.boosts == 1)
    try await Task.sleep(for: .milliseconds(1220))
    #expect(await !perception.fastObserve(maxAgeMs: 5000).isBurstFrame)
    await perception.stop()
  }

  @Test func localizedCropAndLegacyDecoding() async throws {
    let source = MockFrames()
    let perception = MacScreenPerception(source: source, readAX: {
      MacAXObserverSnapshotter.prune(.init(role: "AXGroup", children:
        Array(repeating: .init(role: "AXButton", clickable: true), count: 3)))
    }, changes: { AsyncStream { $0.finish() } })
    let history = History()
    let stream = await perception.observations()
    let collect = Task { for await item in stream { await history.append(item) } }
    await perception.start()
    await source.send(try makeFrame())
    let baseline = try await history.wait(1)
    #expect(!baseline.needsVisionFallback && baseline.croppedJpegFrame == nil)
    await source.send(try makeFrame(mark: true))
    let update = try await history.wait(2)
    #expect(update.changeRatio == 1.0 / 160)
    #expect(try dimension(update.croppedJpegFrame) == 116)
    let data = try JSONEncoder().encode(update)
    var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    for field in ["scopedBundleID", "needsVisionFallback", "isBurstFrame", "captureLatencyMs"] {
      old.removeValue(forKey: field)
    }
    let decoded = try JSONDecoder().decode(MacObservation.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(!decoded.isBurstFrame && !decoded.needsVisionFallback && decoded.captureLatencyMs == 0)
    await perception.stop()
    await collect.value
  }

  private func makeFrame(mark: Bool = false) throws -> ScreenFrame {
    var buffer: CVPixelBuffer?
    let result = CVPixelBufferCreate(nil, 1600, 400, kCVPixelFormatType_32BGRA, nil, &buffer)
    try #require(result == kCVReturnSuccess)
    let pixels = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixels, [])
    defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    let address = try #require(CVPixelBufferGetBaseAddress(pixels))
    memset(address, 255, CVPixelBufferGetBytesPerRow(pixels) * 400)
    if mark {
      memset(address.advanced(by: 201 * CVPixelBufferGetBytesPerRow(pixels) + 800 * 4), 0, 100 * 4)
    }
    return .init(pixels: pixels, displayID: 1, points: CGRect(x: 0, y: 0, width: 800, height: 200), masks: [])
  }

  private func dimension(_ bytes: Data?) throws -> Int {
    let data = try #require(bytes)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return max(image.width, image.height)
  }
}

private actor History {
  private var items: [MacObservation] = []
  var count: Int { items.count }
  func append(_ item: MacObservation) { items.append(item) }
  func wait(_ number: Int) async throws -> MacObservation {
    let deadline = ContinuousClock.now + .seconds(5)
    while items.count < number && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(items.count >= number)
    return items[number - 1]
  }
}

private actor MockFrames: ScreenFrameSource {
  private var output: AsyncStream<ScreenFrame>.Continuation?
  private(set) var ids: Set<CGWindowID> = []
  let unavailable: Bool
  init(unavailable: Bool = false) { self.unavailable = unavailable }
  func frames(excluding ids: Set<CGWindowID>) -> AsyncStream<ScreenFrame> {
    self.ids = ids
    let pair = AsyncStream<ScreenFrame>.makeStream()
    output = pair.continuation
    if unavailable { output?.finish() }
    return pair.stream
  }
  func send(_ frame: ScreenFrame) { output?.yield(frame) }
  private(set) var boosts = 0
  private(set) var scope: String?
  func frames(excluding ids: Set<CGWindowID>, scope: String?) -> AsyncStream<ScreenFrame> {
    self.scope = scope
    return frames(excluding: ids)
  }
  func boost() { boosts += 1 }
  func stop() { output?.finish() }
}
