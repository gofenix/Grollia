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

  func jpeg(_ context: CIContext, crop: CGRect? = nil) -> Data? {
    var image = CIImage(cvPixelBuffer: pixels)
    if let crop {
      let unit = crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      guard !unit.isEmpty else { return nil }
      let w = image.extent.width, h = image.extent.height
      image = image.cropped(to: CGRect(x: unit.minX * w, y: (1 - unit.maxY) * h,
                                       width: unit.width * w, height: unit.height * h).integral)
    }
    let scale = min(1, 1280 / max(image.extent.width, image.extent.height))
    image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
      .transformed(by: .init(scaleX: scale, y: scale))
    let data = NSMutableData()
    guard let cg = context.createCGImage(image, from: image.extent),
          let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, cg,
      [kCGImageDestinationLossyCompressionQuality: 0.68] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}

protocol ScreenFrameSource: Sendable {
  func frames(excluding ids: Set<CGWindowID>) async -> AsyncStream<ScreenFrame>
  func boost() async
  func stop() async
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

  private func configuration(_ id: CGDirectDisplayID, fps: Int32) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    let mode = CGDisplayCopyDisplayMode(id)
    config.width = mode?.pixelWidth ?? CGDisplayPixelsWide(id)
    config.height = mode?.pixelHeight ?? CGDisplayPixelsHigh(id)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.showsCursor = false
    config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
    config.queueDepth = 3
    return config
  }

  func frames(excluding ids: Set<CGWindowID>) async -> AsyncStream<ScreenFrame> {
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
      let filter = SCContentFilter(display: display, excludingWindows: windows)
      let sink = FrameSink(output, id: display.displayID, masks: masks)
      let capture = SCStream(filter: filter, configuration: configuration(display.displayID, fps: 3),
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

  func boost() async {
    guard let stream, let sink else { return }
    restore?.cancel()
    restore = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      if !Task.isCancelled { await self?.idle() }
    }
    try? await stream.updateConfiguration(configuration(sink.id, fps: 10))
  }

  private func idle() async {
    guard let stream, let sink else { return }
    try? await stream.updateConfiguration(configuration(sink.id, fps: 3))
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
  private let readAX: @Sendable () async -> AXSnapshot
  private let changes: @Sendable () -> AsyncStream<AXChangeSignal>
  private var subscribers: [UUID: AsyncStream<MacObservation>.Continuation] = [:]
  private var frameTask: Task<Void, Never>?, axTask: Task<Void, Never>?
  private var excluded: Set<CGWindowID> = []
  private var overlayRects: [CGRect] = []
  private var differ = ScreenTileDiffer()
  private var latest: (ScreenFrame, TileDiffResult)?
  private lazy var context = CIContext()
  private var sequence: UInt64 = 0
  private var generation = 0
  private var running = false

  public init() {
    let ax = MacAXObserverSnapshotter()
    source = DisplaySource()
    readAX = { await ax.snapshot() }
    changes = { ax.changes() }
  }

  init(source: any ScreenFrameSource, readAX: @escaping @Sendable () async -> AXSnapshot,
       changes: @escaping @Sendable () -> AsyncStream<AXChangeSignal>) {
    self.source = source
    self.readAX = readAX
    self.changes = changes
  }

  public func observations() -> AsyncStream<MacObservation> {
    let key = UUID()
    let (stream, output) = AsyncStream<MacObservation>.makeStream(bufferingPolicy: .bufferingNewest(1))
    subscribers[key] = output
    output.onTermination = { [weak self] _ in Task { await self?.remove(key) } }
    return stream
  }

  private func remove(_ key: UUID) { subscribers[key] = nil }

  public func start() async {
    guard !running else { return }
    running = true
    let events = changes()
    axTask = Task { [weak self] in
      for await _ in events {
        guard !Task.isCancelled else { break }
        await self?.axChanged()
      }
    }
    await startFrames()
  }

  private func startFrames() async {
    let token = generation
    let frames = await source.frames(excluding: excluded)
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
    if token == generation { latest = nil; frameTask = nil }
  }

  public func stop() async {
    running = false
    axTask?.cancel()
    axTask = nil
    for output in subscribers.values { output.finish() }
    subscribers.removeAll()
    await resetFrames()
  }

  private func resetFrames() async {
    generation += 1
    frameTask?.cancel()
    frameTask = nil
    latest = nil
    differ = .init()
    await source.stop()
  }

  public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) async {
    guard ids != excluded else { return }
    excluded = ids
    guard running else { return }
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
    latest = (frame, diff)
    if diff.hasMeaningfulChange {
      _ = await observe(includeJPEG: true, crop: nil, changed: true, automatic: true)
    }
  }

  private func axChanged() async {
    _ = await observe(includeJPEG: false, crop: nil, changed: false, automatic: true)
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
    Task { await source.boost() }
    return await captureNow()
  }

  private func observe(includeJPEG: Bool, crop: CGRect?, changed: Bool, automatic: Bool) async -> MacObservation {
    let token = generation
    let ax = await readAX()
    let frame = latest?.0, diff = latest?.1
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
      jpegFrame: includeJPEG ? frame?.jpeg(context) : nil,
      croppedJpegFrame: includeJPEG && crop != nil ? frame?.jpeg(context, crop: crop) : nil)
    if !automatic || (running && token == generation && !Task.isCancelled) {
      for output in subscribers.values { output.yield(observation) }
    }
    return observation
  }
}
