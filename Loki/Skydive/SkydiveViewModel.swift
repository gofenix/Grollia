import AppKit
import CoreGraphics
import Foundation
import Observation

enum SkydivePhase: String, Equatable, Sendable {
  case idle, connecting, listening, speaking, acting, softHeld, humanHeld, confirming, error

  var title: String {
    switch self {
    case .idle: "待命"
    case .connecting: "正在连接"
    case .listening: "正在聆听"
    case .speaking: "正在说话"
    case .acting: "正在操作"
    case .softHeld: "已暂停"
    case .humanHeld: "已接管"
    case .confirming: "等待确认"
    case .error: "无法继续"
    }
  }

  var isHeld: Bool { self == .softHeld || self == .humanHeld }
}

enum SkydiveBackendChoice: String, CaseIterable, Identifiable, Equatable, Sendable {
  case openAIRealtime, geminiLive, localSpeech

  var id: String { rawValue }

  var title: String {
    switch self {
    case .openAIRealtime: "OpenAI Realtime"
    case .geminiLive: "Gemini Live"
    case .localSpeech: "本机免 Key 语音"
    }
  }
}

enum SkydiveRiskCategory: String, Equatable, Sendable {
  case money, delete, send, security

  var badgeTitle: String {
    switch self {
    case .money: "支付/转账"
    case .delete: "删除"
    case .send: "发送消息"
    case .security: "敏感安全"
    }
  }
}

struct SkydivePermissionItem: Identifiable, Equatable, Sendable {
  var id: String
  var title: String
  var granted: Bool
  var settingsURL: URL?
  var detail: String

  static let microphoneID = "microphone"
  static let speechRecognitionID = "speechRecognition"
  static let screenRecordingID = "screenRecording"
  static let accessibilityID = "accessibility"

  static func placeholders() -> [SkydivePermissionItem] {
    [
      SkydivePermissionItem(
        id: microphoneID, title: "麦克风", granted: false,
        settingsURL: privacyURL("Microphone"), detail: "听取语音指令"),
      SkydivePermissionItem(
        id: speechRecognitionID, title: "语音识别", granted: false,
        settingsURL: privacyURL("SpeechRecognition"), detail: "本机免 Key 模式需要"),
      SkydivePermissionItem(
        id: screenRecordingID, title: "屏幕录制", granted: false,
        settingsURL: privacyURL("ScreenCapture"), detail: "读取当前界面"),
      SkydivePermissionItem(
        id: accessibilityID, title: "辅助功能", granted: false,
        settingsURL: privacyURL("Accessibility"), detail: "点击与输入操作"),
    ]
  }

  /// Prefers the macOS Settings deep link, then the legacy Privacy pane URL.
  static func privacyURL(_ pane: String) -> URL? {
    let candidates = [
      "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_\(pane)",
      "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)",
    ]
    return candidates.lazy.compactMap(URL.init(string:)).first
  }
}

struct SkydiveConfirmRequest: Identifiable, Equatable, Sendable {
  var id: UUID
  var riskTitle: String
  var riskCategory: SkydiveRiskCategory
  var targetLabel: String
  var summary: String
  var amountOrRecipient: String?
  var expiresAt: Date

  init(
    id: UUID = UUID(), riskTitle: String = "", riskCategory: SkydiveRiskCategory,
    targetLabel: String, summary: String, amountOrRecipient: String? = nil, expiresAt: Date
  ) {
    self.id = id
    self.riskTitle = riskTitle
    self.riskCategory = riskCategory
    self.targetLabel = targetLabel
    self.summary = summary
    self.amountOrRecipient = amountOrRecipient
    self.expiresAt = expiresAt
  }

  var resolvedRiskTitle: String {
    let trimmed = riskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? riskCategory.badgeTitle : trimmed
  }
}

struct SkydiveActionPulse: Equatable, Sendable {
  var id: UUID
  /// Quartz / CGEvent / Accessibility global rect: origin top-left of the primary
  /// display, Y increases downward. Matches LokiCore AX `bounds` `[left, top, right, bottom]`.
  var screenRect: CGRect
  var label: String

  init(id: UUID = UUID(), screenRect: CGRect, label: String) {
    self.id = id
    self.screenRect = screenRect
    self.label = label
  }
}

enum SkydiveControlModeChoice: String, CaseIterable, Identifiable, Equatable, Sendable {
  case fullControl, backgroundOnly, guideOnly

  var id: String { rawValue }

  var title: String {
    switch self {
    case .fullControl: "全权操控"
    case .backgroundOnly: "后台不抢鼠标"
    case .guideOnly: "仅标注指导"
    }
  }

  var shortTitle: String {
    switch self {
    case .fullControl: "全权"
    case .backgroundOnly: "后台"
    case .guideOnly: "仅指导"
    }
  }
}

struct SkydiveAnnotationOverlay: Identifiable, Equatable, Sendable {
  enum Style: String, Equatable, Sendable {
    case spotlight, callout, arrow
  }

  var id: UUID
  /// Quartz / CGEvent / Accessibility global rect (top-left origin).
  var screenRect: CGRect
  var label: String
  var stepNumber: Int?
  var style: Style
  var expiresAt: Date

  init(
    id: UUID = UUID(), screenRect: CGRect, label: String, stepNumber: Int? = nil,
    style: Style = .callout, expiresAt: Date
  ) {
    self.id = id
    self.screenRect = screenRect
    self.label = label
    self.stepNumber = stepNumber
    self.style = style
    self.expiresAt = expiresAt
  }

  var isExpired: Bool { expiresAt.timeIntervalSinceNow <= 0 }
}

struct SkydiveCursorOverlayState: Equatable, Sendable {
  /// Quartz / CGEvent global point (top-left origin).
  var position: CGPoint
  var label: String
  var clickRippleToken: UUID?
  var visible: Bool

  init(
    position: CGPoint, label: String = "Loki", clickRippleToken: UUID? = nil, visible: Bool = true
  ) {
    self.position = position
    self.label = label
    self.clickRippleToken = clickRippleToken
    self.visible = visible
  }
}

struct SkydiveBackgroundJobBadge: Identifiable, Equatable, Sendable {
  var id: UUID
  var title: String
  var status: String

  init(id: UUID = UUID(), title: String, status: String) {
    self.id = id
    self.title = title
    self.status = status
  }
}

struct SkydiveAppScopeOption: Identifiable, Equatable, Sendable {
  /// Bundle identifier.
  var id: String
  var name: String

  init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}

/// UI-facing session state. Integration maps `SkydiveCoordinator` onto the live
/// fields and assigns the action closures; none of the overlay views import LokiCore.
@MainActor @Observable
final class SkydiveViewModel {
  var isSessionActive = false
  var phase: SkydivePhase = .idle
  var isMuted = false
  var micLevel: Double = 0
  var speakerLevel: Double = 0
  var userCaption = ""
  var agentCaption = ""
  var currentActionSummary: String?
  var activeBackend: SkydiveBackendChoice = .localSpeech
  var errorMessage: String?
  var activePulse: SkydiveActionPulse?
  var pendingConfirmation: SkydiveConfirmRequest?
  var permissions: [SkydivePermissionItem] = SkydivePermissionItem.placeholders()

  var openAIKeyInput = ""
  var geminiKeyInput = ""
  var openAIKeySaved = false
  var geminiKeySaved = false
  var openAIModel = "gpt-realtime"
  var geminiModel = "gemini-2.5-flash-native-audio-preview"
  var doubleEscStopEnabled = true
  var mouseTakeoverEnabled = true

  var controlMode: SkydiveControlModeChoice = .fullControl
  var fastPathEnabled = true
  var fastPathBadge: String?
  var showScreenBorder = true
  var showAnimatedCursor = true
  var globalHotkeyEnabled = true
  var scopedBundleID: String?
  var availableApps: [SkydiveAppScopeOption] = []
  var annotations: [SkydiveAnnotationOverlay] = []
  var cursorState: SkydiveCursorOverlayState?
  var backgroundJobs: [SkydiveBackgroundJobBadge] = []
  /// Settings preview lights the canvas without starting a voice session.
  var previewCanvasActive = false

  @ObservationIgnored var onStartSession: @MainActor () -> Void = {}
  @ObservationIgnored var onStopSession: @MainActor () -> Void = {}
  @ObservationIgnored var onToggleMute: @MainActor () -> Void = {}
  @ObservationIgnored var onEmergencyStop: @MainActor () -> Void = {}
  @ObservationIgnored var onResumeAfterHold: @MainActor () -> Void = {}
  @ObservationIgnored var onApproveConfirmation: @MainActor () -> Void = {}
  @ObservationIgnored var onRejectConfirmation: @MainActor () -> Void = {}
  @ObservationIgnored var onSaveSettings: @MainActor () -> Void = {}
  @ObservationIgnored var onRefreshPermissions: @MainActor () -> Void = {}
  @ObservationIgnored var onSetControlMode: @MainActor (SkydiveControlModeChoice) -> Void = { _ in }
  @ObservationIgnored var onClearAnnotations: @MainActor () -> Void = {}
  @ObservationIgnored var onPreviewCanvasDemo: @MainActor () -> Void = {}
  @ObservationIgnored var onStopBackgroundJob: @MainActor (UUID) -> Void = { _ in }
  @ObservationIgnored var onRefreshApps: @MainActor () -> Void = {}

  @ObservationIgnored private var fastPathClearTask: Task<Void, Never>?


  var isHeld: Bool { phase.isHeld }

  var needsAttention: Bool { pendingConfirmation != nil || phase == .confirming }

  var canvasVisible: Bool { isSessionActive || previewCanvasActive }

  var scopedAppName: String? {
    guard let scopedBundleID else { return nil }
    return availableApps.first(where: { $0.id == scopedBundleID })?.name ?? scopedBundleID
  }

  var liveAnnotations: [SkydiveAnnotationOverlay] {
    annotations.filter { !$0.isExpired }
  }

  func startSession() { onStartSession() }
  func stopSession() { onStopSession() }
  func toggleMute() { onToggleMute() }
  func emergencyStop() { onEmergencyStop() }
  func resumeAfterHold() { onResumeAfterHold() }
  func approveConfirmation() { onApproveConfirmation() }
  func rejectConfirmation() { onRejectConfirmation() }
  func saveSettings() { onSaveSettings() }
  func refreshPermissions() { onRefreshPermissions() }
  func refreshApps() { onRefreshApps() }

  func setControlMode(_ mode: SkydiveControlModeChoice) {
    controlMode = mode
    onSetControlMode(mode)
    saveSettings()
  }

  func presentFastPathBadge(_ text: String) {
    fastPathBadge = text
    fastPathClearTask?.cancel()
    fastPathClearTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard let self, !Task.isCancelled else { return }
      if self.fastPathBadge == text { self.fastPathBadge = nil }
    }
  }

  func clearAnnotations() {
    annotations = []
    onClearAnnotations()
  }

  func stopBackgroundJob(_ id: UUID) {
    backgroundJobs.removeAll { $0.id == id }
    onStopBackgroundJob(id)
  }

  func previewCanvasDemo() { onPreviewCanvasDemo() }

  func clearOpenAIKey() {
    openAIKeyInput = ""
    openAIKeySaved = false
    onSaveSettings()
  }

  func clearGeminiKey() {
    geminiKeyInput = ""
    geminiKeySaved = false
    onSaveSettings()
  }

}
