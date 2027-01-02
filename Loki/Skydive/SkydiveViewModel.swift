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

  @ObservationIgnored var onStartSession: @MainActor () -> Void = {}
  @ObservationIgnored var onStopSession: @MainActor () -> Void = {}
  @ObservationIgnored var onToggleMute: @MainActor () -> Void = {}
  @ObservationIgnored var onEmergencyStop: @MainActor () -> Void = {}
  @ObservationIgnored var onResumeAfterHold: @MainActor () -> Void = {}
  @ObservationIgnored var onApproveConfirmation: @MainActor () -> Void = {}
  @ObservationIgnored var onRejectConfirmation: @MainActor () -> Void = {}
  @ObservationIgnored var onSaveSettings: @MainActor () -> Void = {}
  @ObservationIgnored var onRefreshPermissions: @MainActor () -> Void = {}

  var isHeld: Bool { phase.isHeld }

  var needsAttention: Bool { pendingConfirmation != nil || phase == .confirming }

  func startSession() { onStartSession() }
  func stopSession() { onStopSession() }
  func toggleMute() { onToggleMute() }
  func emergencyStop() { onEmergencyStop() }
  func resumeAfterHold() { onResumeAfterHold() }
  func approveConfirmation() { onApproveConfirmation() }
  func rejectConfirmation() { onRejectConfirmation() }
  func saveSettings() { onSaveSettings() }
  func refreshPermissions() { onRefreshPermissions() }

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
