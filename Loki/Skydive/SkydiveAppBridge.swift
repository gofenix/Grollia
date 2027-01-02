import AppKit
import AVFoundation
import LokiCore

@MainActor final class SkydiveAppBridge {
  static let shared = SkydiveAppBridge()
  let model = SkydiveViewModel()
  private let overlay = SkydiveOverlayController()
  private let keys = SkydiveKeychainStore()
  private var session: SkydiveCoordinator?
  private var startup: Task<Void, Never>?
  private var stopping: Task<Void, Never>?
  private var saved = Set<SkydiveVoiceProvider>()
  private let defaults = UserDefaults.standard

  private init() {
    if let data = defaults.data(forKey: "skydive.voice"),
      let config = try? JSONDecoder().decode(SkydiveVoiceConfig.self, from: data) {
      model.activeBackend = .init(rawValue: config.provider.rawValue) ?? .localSpeech
      model.openAIModel = config.openAIModel
      model.geminiModel = config.geminiModel
    }
    model.mouseTakeoverEnabled = defaults.object(forKey: "skydive.mouse") as? Bool ?? true
    model.doubleEscStopEnabled = defaults.object(forKey: "skydive.escape") as? Bool ?? true
    model.onRefreshPermissions = { [weak self] in self?.refresh() }
    model.onSaveSettings = { [weak self] in self?.save() }
    model.onStopSession = { [weak self] in self?.stop() }
    model.onToggleMute = { [weak self] in
      guard let self, let session else { return }
      model.isMuted.toggle()
      let muted = model.isMuted
      Task { await session.setMuted(muted) }
    }
    model.onEmergencyStop = { [weak self] in Task { await self?.session?.takeover(.explicitStop) } }
    model.onResumeAfterHold = { [weak self] in Task { await self?.session?.resume() } }
    model.onApproveConfirmation = { [weak self] in Task { await self?.session?.confirm(true) } }
    model.onRejectConfirmation = { [weak self] in Task { await self?.session?.confirm(false) } }
  }

  private var config: SkydiveVoiceConfig {
    .init(provider: .init(rawValue: model.activeBackend.rawValue) ?? .localSpeech,
      openAIModel: model.openAIModel, geminiModel: model.geminiModel)
  }

  private func refresh() {
    let status = SkydivePermissionProbe.current()
    let states = [status.microphone, status.speechRecognition, status.screenRecording, status.accessibility]
    for (i, value) in states.enumerated() { model.permissions[i].granted = value == .granted }
    do {
      for provider in [SkydiveVoiceProvider.openAIRealtime, .geminiLive] {
        if try keys.storedKey(for: provider) != nil { saved.insert(provider) } else { saved.remove(provider) }
      }
      model.openAIKeySaved = saved.contains(.openAIRealtime)
      model.geminiKeySaved = saved.contains(.geminiLive)
    } catch { model.errorMessage = "无法读取钥匙串" }
  }

  private func save() {
    do {
      defaults.set(try JSONEncoder().encode(config), forKey: "skydive.voice")
      defaults.set(model.mouseTakeoverEnabled, forKey: "skydive.mouse")
      defaults.set(model.doubleEscStopEnabled, forKey: "skydive.escape")
      for (provider, input, keep) in [(SkydiveVoiceProvider.openAIRealtime, model.openAIKeyInput, model.openAIKeySaved),
        (.geminiLive, model.geminiKeyInput, model.geminiKeySaved)] {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { try keys.setKey(key, for: provider) }
        else if saved.contains(provider) && !keep { try keys.setKey(nil, for: provider) }
      }
      model.openAIKeyInput = ""
      model.geminiKeyInput = ""
      model.errorMessage = nil
      refresh()
    } catch { model.errorMessage = "保存失败，请检查钥匙串访问权限" }
  }

  func toggle(store: SessionStore, threadID: UUID) {
    if model.isSessionActive { stop(); return }
    guard stopping == nil else { return }
    model.isSessionActive = true
    model.isMuted = false
    model.phase = .connecting
    model.userCaption = ""
    model.agentCaption = ""
    model.errorMessage = nil
    overlay.show(model: model)
    startup = Task { [self] in
      do {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceError.audioFormat }
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess(),
          AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        else { throw VoiceError.disconnected }
        let coordinator = try SkydiveCoordinator(store: store, threadID: threadID, config: config)
        session = coordinator
        coordinator.changed = { [weak self] in self?.sync() }
        coordinator.pulse = { [weak self] rect, label in
          self?.overlay.flashActionPulse(.init(screenRect: rect, label: label))
        }
        try await coordinator.start(excluding: overlay.excludedWindowIDs,
          mouse: model.mouseTakeoverEnabled, escape: model.doubleEscStopEnabled)
      } catch {
        guard !Task.isCancelled else { return }
        model.phase = .error
        switch error {
        case VoiceError.missingKey: model.errorMessage = "请在实时语音设置中保存密钥"
        case VoiceError.speechUnavailable: model.errorMessage = "本机语音识别不可用，请检查权限与语言包"
        case VoiceError.invalidPayload: model.errorMessage = "请在 Pi 单聊中启动实时语音"
        default: model.errorMessage = "无法连接，请检查语音设置与系统权限"
        }
      }
    }
  }

  private func sync() {
    guard let session, model.isSessionActive else { return }
    model.phase = .init(rawValue: session.phase.rawValue) ?? .error
    model.micLevel = session.microphone
    model.speakerLevel = session.speaker
    model.userCaption = session.userCaption
    model.agentCaption = session.agentCaption
    model.errorMessage = session.errorMessage
    model.pendingConfirmation = session.pending.map {
      .init(id: $0.actionID, riskCategory: .init(rawValue: $0.riskCategory.rawValue) ?? .security,
        targetLabel: $0.targetLabel, summary: $0.summary, amountOrRecipient: $0.amountOrRecipient,
        expiresAt: $0.expiresAt)
    }
  }

  var needsShutdown: Bool { model.isSessionActive || stopping != nil }

  private func stop() {
    guard model.isSessionActive else { return }
    startup?.cancel()
    model.isSessionActive = false
    model.pendingConfirmation = nil
    model.phase = .idle
    overlay.hide()
    stopping = Task { [session, startup] in
      await session?.shutdown()
      await startup?.value
      self.session = nil
      self.startup = nil
      stopping = nil
    }
  }

  func shutdown() async {
    stop()
    await stopping?.value
  }
}
