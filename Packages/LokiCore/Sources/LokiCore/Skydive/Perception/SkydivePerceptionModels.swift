import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import Speech

public struct SkydivePermissionStatus: Sendable, Equatable {
  public enum State: Sendable, Equatable { case granted, denied, notDetermined, unavailable }
  public var microphone, speechRecognition, screenRecording, accessibility: State

  public init(microphone: State, speechRecognition: State, screenRecording: State, accessibility: State) {
    self.microphone = microphone
    self.speechRecognition = speechRecognition
    self.screenRecording = screenRecording
    self.accessibility = accessibility
  }
}

public enum SkydivePermissionProbe {
  public enum Permission: String, Sendable {
    case microphone = "Microphone", speechRecognition = "SpeechRecognition"
    case screenRecording = "ScreenCapture", accessibility = "Accessibility"

    public var settingsURL: URL? {
      URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(rawValue)")
    }
  }

  /// Screen and AX preflight APIs cannot distinguish first use from a refusal.
  public static func current() -> SkydivePermissionStatus {
    typealias State = SkydivePermissionStatus.State
    let microphone: State = switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: .granted
    case .denied: .denied
    case .notDetermined: .notDetermined
    default: .unavailable
    }
    let speech: State = switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized: .granted
    case .denied: .denied
    case .notDetermined: .notDetermined
    default: .unavailable
    }
    return .init(
      microphone: microphone, speechRecognition: speech,
      screenRecording: CGMainDisplayID() == 0 ? .unavailable :
        (CGPreflightScreenCaptureAccess() ? .granted : .denied),
      accessibility: AXIsProcessTrusted() ? .granted : .denied)
  }
}

public struct ScreenAXNode: Codable, Sendable, Equatable {
  public let id, role, title, value: String
  /// Global screen points, [left, top, right, bottom].
  public let bounds: [Double]
  public let clickable, editable, focused, secureRedacted: Bool

  public init(id: String, role: String, title: String, value: String, bounds: [Double],
              clickable: Bool, editable: Bool, focused: Bool, secureRedacted: Bool) {
    self.id = id
    self.role = role
    self.title = title
    self.value = secureRedacted ? "[REDACTED]" : value
    self.bounds = bounds
    self.clickable = clickable
    self.editable = editable
    self.focused = focused
    self.secureRedacted = secureRedacted
  }
}

public struct MacObservation: Codable, Sendable, Equatable {
  public let observationID, timestampMs: UInt64
  public let displayID: UInt32
  public let displayWidthPt, displayHeightPt, scaleFactor: Double
  public let frontmostAppName, frontmostBundleID, windowTitle: String
  public let nodes: [ScreenAXNode]
  public let truncated, axAvailable: Bool
  public let screenHash: String
  /// Normalized display coordinates with a top-left origin.
  public let changedRectNorm: CGRect?
  public let changeRatio: Double
  public let jpegFrame, croppedJpegFrame: Data?

  public var scopedBundleID: String? = nil
  public var needsVisionFallback: Bool = false
  public var isBurstFrame: Bool = false
  public var captureLatencyMs: Int = 0

  public func compactTextSummary(maxNodes: Int = 80) -> String {
    func short(_ text: String) -> String {
      text.prefix(100).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    var lines = ["#\(observationID) \(short(frontmostAppName)) [\(frontmostBundleID)] \(short(windowTitle)) \(displayWidthPt.rounded())×\(displayHeightPt.rounded())pt"]
    guard axAvailable else { return lines[0] + " AX unavailable" }
    let visible = nodes.sorted { $0.focused && !$1.focused }.prefix(max(0, maxNodes))
    for node in visible {
      let flags = [node.focused ? "focused" : "", node.clickable ? "click" : "",
                   node.editable ? "edit" : ""]
      let bounds = node.bounds.map { String(format: "%.0f", $0) }.joined(separator: ",")
      let value = node.secureRedacted ? "[REDACTED]" : short(node.value)
      lines.append(([node.id, node.role, short(node.title), value, bounds] + flags)
        .filter { !$0.isEmpty }.joined(separator: " "))
    }
    if truncated || visible.count < nodes.count { lines.append("… truncated") }
    return lines.joined(separator: "\n")
  }
}

public struct RunningAppOption: Identifiable, Codable, Sendable, Equatable {
  public var id: String { bundleID }
  public let bundleID, name: String
  public let pid: Int32

  public init(bundleID: String, name: String, pid: Int32) {
    self.bundleID = bundleID
    self.name = name
    self.pid = pid
  }
}

public enum MacRunningAppsProbe {
  public static func listUserApps() -> [RunningAppOption] {
    var seen = Set<String>()
    return NSWorkspace.shared.runningApplications.compactMap { app -> RunningAppOption? in
      guard app.activationPolicy == .regular, !app.isTerminated,
            let id = app.bundleIdentifier, !id.isEmpty, seen.insert(id).inserted else { return nil }
      return .init(bundleID: id, name: app.localizedName ?? id, pid: app.processIdentifier)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

public struct PerceptionMetrics: Sendable, Equatable {
  public internal(set) var framesEvaluated = 0
  public internal(set) var framesEmitted = 0
  public internal(set) var framesSuppressedStatic = 0
  public internal(set) var warmCacheHits = 0
  public internal(set) var burstFramesEmitted = 0
}

// Synthesized decoding requires even defaulted non-optional fields in older recordings.
extension MacObservation {
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    observationID = try values.decode(UInt64.self, forKey: .observationID)
    timestampMs = try values.decode(UInt64.self, forKey: .timestampMs)
    displayID = try values.decode(UInt32.self, forKey: .displayID)
    displayWidthPt = try values.decode(Double.self, forKey: .displayWidthPt)
    displayHeightPt = try values.decode(Double.self, forKey: .displayHeightPt)
    scaleFactor = try values.decode(Double.self, forKey: .scaleFactor)
    frontmostAppName = try values.decode(String.self, forKey: .frontmostAppName)
    frontmostBundleID = try values.decode(String.self, forKey: .frontmostBundleID)
    windowTitle = try values.decode(String.self, forKey: .windowTitle)
    nodes = try values.decode([ScreenAXNode].self, forKey: .nodes)
    truncated = try values.decode(Bool.self, forKey: .truncated)
    axAvailable = try values.decode(Bool.self, forKey: .axAvailable)
    screenHash = try values.decode(String.self, forKey: .screenHash)
    changedRectNorm = try values.decodeIfPresent(CGRect.self, forKey: .changedRectNorm)
    changeRatio = try values.decode(Double.self, forKey: .changeRatio)
    jpegFrame = try values.decodeIfPresent(Data.self, forKey: .jpegFrame)
    croppedJpegFrame = try values.decodeIfPresent(Data.self, forKey: .croppedJpegFrame)
    scopedBundleID = try values.decodeIfPresent(String.self, forKey: .scopedBundleID)
    needsVisionFallback = try values.decodeIfPresent(Bool.self, forKey: .needsVisionFallback) ?? false
    isBurstFrame = try values.decodeIfPresent(Bool.self, forKey: .isBurstFrame) ?? false
    captureLatencyMs = try values.decodeIfPresent(Int.self, forKey: .captureLatencyMs) ?? 0
  }
}
