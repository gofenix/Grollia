import CoreImage
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Retains a completed capture buffer. Consumers only lock it for reading.
struct ScreenFrame: @unchecked Sendable {
  let pixels: CVPixelBuffer
  let displayID: UInt32
  let points: CGRect
  let masks: [CGRect]

  func compare(using differ: inout ScreenTileDiffer) -> TileDiffResult? {
    guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
    let stride = CVPixelBufferGetBytesPerRow(pixels), height = CVPixelBufferGetHeight(pixels)
    return differ.compare(.init(start: base, count: height * stride),
                          width: CVPixelBufferGetWidth(pixels), height: height, bytesPerRow: stride)
  }

  func jpeg(_ context: CIContext, crop: CGRect? = nil, limit: CGFloat = 1280) -> Data? {
    var image = CIImage(cvPixelBuffer: pixels)
    if let crop {
      let unit = crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      guard !unit.isEmpty else { return nil }
      let w = image.extent.width, h = image.extent.height
      image = image.cropped(to: CGRect(x: unit.minX * w, y: (1 - unit.maxY) * h,
                                       width: unit.width * w, height: unit.height * h).integral)
    }
    let scale = min(1, limit / max(image.extent.width, image.extent.height))
    image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
      .transformed(by: .init(scaleX: scale, y: scale))
    let data = NSMutableData()
    guard let cg = context.createCGImage(image, from: CGRect(origin: .zero, size: CGSize(width: max(1, image.extent.width.rounded()),
            height: max(1, image.extent.height.rounded())))),
          let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, cg,
      [kCGImageDestinationLossyCompressionQuality: crop == nil ? 0.68 : 0.88] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}

protocol ScreenFrameSource: Sendable {
  func frames(excluding ids: Set<CGWindowID>) async -> AsyncStream<ScreenFrame>
  func frames(excluding ids: Set<CGWindowID>, scope: String?) async -> AsyncStream<ScreenFrame>
  func boost() async
  func boost(until deadline: ContinuousClock.Instant) async
  func stop() async
}

extension ScreenFrameSource {
  func boost(until deadline: ContinuousClock.Instant) async { await boost() }

  func frames(excluding ids: Set<CGWindowID>, scope: String?) async -> AsyncStream<ScreenFrame> {
    guard scope == nil else { return AsyncStream { $0.finish() } }
    return await frames(excluding: ids)
  }
}

private final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
  let output: AsyncStream<ScreenFrame>.Continuation
  let id: CGDirectDisplayID
  let points: CGRect
  let masks: [CGRect]

  init(_ output: AsyncStream<ScreenFrame>.Continuation, id: CGDirectDisplayID, masks: [CGRect]) {
    self.output = output
    self.id = id
    points = CGDisplayBounds(id)
    self.masks = masks
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) { output.finish() }

  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
              of type: SCStreamOutputType) {
    guard type == .screen, sampleBuffer.isValid,
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
          let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
          let pixels = sampleBuffer.imageBuffer else { return }
    output.yield(.init(pixels: pixels, displayID: id, points: points, masks: masks))
  }
}

private actor DisplaySource: ScreenFrameSource {
  private var stream: SCStream?
  private var sink: FrameSink?
  private var restore: Task<Void, Never>?
  private var generation = 0

  private func configuration(_ id: CGDirectDisplayID, burst: Bool) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    let mode = CGDisplayCopyDisplayMode(id)
    config.width = mode?.pixelWidth ?? CGDisplayPixelsWide(id)
    config.height = mode?.pixelHeight ?? CGDisplayPixelsHigh(id)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.showsCursor = false
    config.minimumFrameInterval = burst ? CMTime(value: 1, timescale: 8) : CMTime(value: 2, timescale: 3)
    config.queueDepth = 3
    return config
  }

  func frames(excluding ids: Set<CGWindowID>) async -> AsyncStream<ScreenFrame> {
    await frames(excluding: ids, scope: nil)
  }

  func frames(excluding ids: Set<CGWindowID>, scope: String?) async -> AsyncStream<ScreenFrame> {
    let (frames, output) = AsyncStream<ScreenFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let token = generation
    do {
      guard CGPreflightScreenCaptureAccess() else { output.finish(); return frames }
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      guard generation == token,
            let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
            !display.frame.isEmpty else { output.finish(); return frames }
      let windows = content.windows.filter { ids.contains($0.windowID) }
      let bounds = display.frame
      // The transparent pulse window spans all screens. Exclude its pixels via
      // ScreenCaptureKit only, or its bounds would mask every tile.
      let masks = windows.filter { !$0.frame.contains(bounds) }.map {
        CGRect(x: ($0.frame.minX - bounds.minX) / bounds.width,
               y: ($0.frame.minY - bounds.minY) / bounds.height,
               width: $0.frame.width / bounds.width, height: $0.frame.height / bounds.height)
      }
      let filter: SCContentFilter
      if let scope {
        // Include new popups from the selected process, never other applications.
        let apps = content.applications.filter { !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier == scope }
        guard !apps.isEmpty else { output.finish(); return frames }
        // Exceptions owned by other apps would INCLUDE their windows.
        let pids = Set(apps.map(\.processID))
        let exceptions = windows.filter { window in
          guard let owner = window.owningApplication else { return false }
          return pids.contains(owner.processID)
        }
        filter = SCContentFilter(display: display, including: apps, exceptingWindows: exceptions)
        filter.includeMenuBar = false
      } else {
        filter = SCContentFilter(display: display, excludingWindows: windows)
      }
      let sink = FrameSink(output, id: display.displayID, masks: masks)
      let capture = SCStream(filter: filter, configuration: configuration(display.displayID, burst: false),
                             delegate: sink)
      try capture.addStreamOutput(sink, type: .screen,
                                  sampleHandlerQueue: DispatchQueue(label: "Loki.Skydive.frames"))
      try await capture.startCapture()
      guard token == generation else {
        try? await capture.stopCapture()
        output.finish()
        return frames
      }
      self.sink = sink
      stream = capture
    } catch { output.finish() }
    return frames
  }

  func boost() async { await boost(until: .now + .milliseconds(1200)) }

  func boost(until deadline: ContinuousClock.Instant) async {
    guard deadline > .now, let stream, let sink else { return }
    restore?.cancel()
    restore = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      if !Task.isCancelled { await self?.idle() }
    }
    try? await stream.updateConfiguration(configuration(sink.id, burst: true))
  }

  private func idle() async {
    guard let stream, let sink else { return }
    try? await stream.updateConfiguration(configuration(sink.id, burst: false))
  }

  func stop() async {
    generation += 1
    restore?.cancel()
    sink?.output.finish()
    sink = nil
    let old = stream
    stream = nil
    try? await old?.stopCapture()
  }
}

public actor MacScreenPerception {
  private let source: any ScreenFrameSource
  private let readAX: @Sendable (String?) async -> AXSnapshot
  private let changes: @Sendable (String?) -> AsyncStream<AXChangeSignal>
  private typealias Delivery = (generation: Int, observation: MacObservation)
  private var subscribers: [UUID: AsyncStream<Delivery>.Continuation] = [:]
  private var frameTask: Task<Void, Never>?, axTask: Task<Void, Never>?
  private var excluded: Set<CGWindowID> = []
  private var overlayRects: [CGRect] = []
  private var differ = ScreenTileDiffer()
  private var latest: (ScreenFrame, TileDiffResult)?
  private lazy var context = CIContext()
  private var sequence: UInt64 = 0
  private var generation = 0
  private var running = false

  public private(set) var metrics = PerceptionMetrics()
  private var scope: String?
  private var cache: (value: MacObservation, time: ContinuousClock.Instant)?
  private var burstUntil = ContinuousClock.now
  private var bursting: Bool { .now < burstUntil }
  private var lastEmission: ContinuousClock.Instant?
  private var pending: Task<Void, Never>?

  public init() {
    let ax = MacAXObserverSnapshotter()
    source = DisplaySource()
    readAX = { await ax.snapshot(targetBundleID: $0) }
    changes = { ax.changes(targetBundleID: $0) }
  }

  init(source: any ScreenFrameSource, readAX: @escaping @Sendable () async -> AXSnapshot,
       changes: @escaping @Sendable () -> AsyncStream<AXChangeSignal>) {
    self.source = source
    self.readAX = { _ in await readAX() }
    self.changes = { _ in changes() }
  }

  public func observations() -> AsyncStream<MacObservation> {
    let key = UUID()
    let (stream, output) = AsyncStream<Delivery>.makeStream(bufferingPolicy: .bufferingNewest(1))
    subscribers[key] = output
    output.onTermination = { [weak self] _ in Task { await self?.remove(key) } }
    // A subscriber can be suspended with a desktop frame still buffered during a scope switch.
    return AsyncStream(unfolding: { [weak self] in
      for await item in stream {
        guard let self else { return nil }
        if await self.generation == item.generation { return item.observation }
      }
      return nil
    })
  }

  private func remove(_ key: UUID) { subscribers[key] = nil }

  public func start() async {
    guard !running else { return }
    running = true
    startWatcher()
    await startFrames()
  }

  private func startWatcher() {
    let events = changes(scope)
    axTask = Task { [weak self] in
      for await _ in events {
        guard !Task.isCancelled else { break }
        await self?.axChanged()
      }
    }
  }

  private func startFrames() async {
    let token = generation
    let frames = await source.frames(excluding: excluded, scope: scope)
    guard token == generation, running else { return }
    if bursting { await source.boost(until: burstUntil) }
    guard token == generation, running else { return }
    frameTask = Task { [weak self] in
      for await frame in frames {
        guard !Task.isCancelled else { break }
        await self?.receive(frame, token: token)
      }
      await self?.ended(token)
    }
  }

  private func ended(_ token: Int) {
    if token == generation {
      latest = nil
      cache = nil
      pending?.cancel()
      pending = nil
      frameTask = nil
    }
  }

  public func stop() async {
    running = false
    axTask?.cancel()
    axTask = nil
    burstUntil = .now
    for output in subscribers.values { output.finish() }
    subscribers.removeAll()
    await resetFrames()
  }

  private func resetFrames() async {
    generation += 1
    pending?.cancel()
    pending = nil
    lastEmission = nil
    cache = nil
    frameTask?.cancel()
    frameTask = nil
    latest = nil
    differ = .init()
    await source.stop()
  }

  public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) async {
    guard ids != excluded else { return }
    excluded = ids
    await restart()
  }

  public func setScopedBundleID(_ bundleID: String?) async {
    guard scope != bundleID else { return }
    scope = bundleID
    axTask?.cancel()
    if running { startWatcher() }
    await restart()
  }

  private func restart() async {
    let token = generation + 1
    await resetFrames()
    if running && token == generation { await startFrames() }
  }

  /// Pass updated normalized bounds as the overlay moves. SCStream excludes windows by ID.
  public func setOverlayRects(_ rects: [CGRect]) { overlayRects = rects }

  private func receive(_ frame: ScreenFrame, token: Int) async {
    guard token == generation else { return }
    differ.excludedNormalizedRects = [ScreenTileDiffer.menuBar] + (overlayRects.isEmpty ? frame.masks : overlayRects)
    guard let diff = frame.compare(using: &differ) else { return }
    metrics.framesEvaluated += 1
    guard diff.hasMeaningfulChange else {
      metrics.framesSuppressedStatic += 1
      return
    }
    latest = (frame, diff)
    cache = nil
    scheduleEmission(token)
  }

  // Coalesce to the latest buffer, retaining a trailing update if movement stops.
  private func scheduleEmission(_ token: Int) {
    guard pending == nil else { return }
    let interval: Duration = bursting ? .milliseconds(125) : .nanoseconds(666_666_667)
    let deadline = lastEmission.map { $0 + interval } ?? .now
    pending = Task { [weak self] in
      if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
      guard !Task.isCancelled else { return }
      await self?.emit(token)
    }
  }

  private func emit(_ token: Int) async {
    guard generation == token, !Task.isCancelled else { return }
    pending = nil
    lastEmission = .now
    _ = await observe(includeJPEG: true, crop: nil, changed: true, automatic: true)
  }

  private func axChanged() async {
    guard running, !Task.isCancelled else { return }
    cache = nil
    _ = await observe(includeJPEG: false, crop: nil, changed: false, automatic: true)
  }

  public func notifyActionDispatched() async {
    cache = nil
    burstUntil = .now + .milliseconds(1200)
    if pending != nil {
      pending?.cancel()
      pending = nil
      scheduleEmission(generation)
    }
    await source.boost(until: burstUntil)
  }

  public func fastObserve(maxAgeMs: Int = 150, includeJPEG: Bool = false) async -> MacObservation {
    let now = ContinuousClock.now
    if let cache, cache.value.scopedBundleID == scope, cache.value.isBurstFrame == (now < burstUntil),
       !includeJPEG || cache.value.jpegFrame != nil,
       now - cache.time < .milliseconds(maxAgeMs) {
      metrics.warmCacheHits += 1
      return cache.value
    }
    return await captureNow(includeJPEG: includeJPEG)
  }

  /// Crop uses normalized display coordinates, top-left origin. Start once before consuming events.
  @discardableResult
  public func captureNow(includeJPEG: Bool = true, cropRect: CGRect? = nil) async -> MacObservation {
    await start()
    let deadline = ContinuousClock.now + .milliseconds(500)
    while latest == nil && frameTask != nil && .now < deadline && !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await observe(includeJPEG: includeJPEG, crop: cropRect, changed: false, automatic: false)
  }

  @discardableResult
  public func refreshAfterAction() async -> MacObservation {
    await start()
    await notifyActionDispatched()
    return await captureNow()
  }

  private func observe(includeJPEG: Bool, crop: CGRect?, changed: Bool, automatic: Bool) async -> MacObservation {
    let token = generation
    let started = ContinuousClock.now
    let emission = lastEmission
    let snapshot = await readAX(scope)
    // A slow AX traversal must not re-emit a newer frame after a later burst tick.
    let valid = token == generation && !Task.isCancelled
      && (!changed || (lastEmission == emission && latest != nil))
    let ax = valid && (scope == nil || snapshot.bundle == scope) ? snapshot : AXSnapshot()
    let frame = valid ? latest?.0 : nil, diff = valid ? latest?.1 : nil
    let region = crop ?? diff?.visionCrop(sparseAX: ax.needsVisionFallback)
    let jpeg = includeJPEG ? frame?.jpeg(context) : nil
    let detail = includeJPEG ? region.flatMap { frame?.jpeg(context, crop: $0, limit: crop == nil ? 1024 : 1280) } : nil
    let bounds = frame?.points ?? .zero
    sequence += 1
    let observation = MacObservation(
      observationID: sequence, timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
      displayID: frame?.displayID ?? 0, displayWidthPt: bounds.width, displayHeightPt: bounds.height,
      scaleFactor: frame.map { Double(CVPixelBufferGetWidth($0.pixels)) / max(1, bounds.width) } ?? 1,
      frontmostAppName: ax.app, frontmostBundleID: ax.bundle, windowTitle: ax.window,
      nodes: ax.nodes, truncated: ax.truncated, axAvailable: ax.available,
      screenHash: diff?.frameHash ?? "", changedRectNorm: changed ? diff?.changedNormalizedRect : nil,
      changeRatio: changed ? diff?.changeRatio ?? 0 : 0,
      jpegFrame: jpeg, croppedJpegFrame: detail, scopedBundleID: scope,
      needsVisionFallback: ax.needsVisionFallback, isBurstFrame: bursting,
      captureLatencyMs: Int((ContinuousClock.now - started) / .milliseconds(1)))
    if valid && (!automatic || running) {
      cache = (observation, .now)
      if changed {
        metrics.framesEmitted += 1
        if observation.isBurstFrame { metrics.burstFramesEmitted += 1 }
      }
      for output in subscribers.values { output.yield((token, observation)) }
    }
    return observation
  }
}
