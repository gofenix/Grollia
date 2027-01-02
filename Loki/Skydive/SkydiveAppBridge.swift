import AppKit
import Carbon.HIToolbox
import AVFoundation
import LokiCore

@MainActor final class SkydiveAppBridge {
  static let shared = SkydiveAppBridge()
  let model = SkydiveViewModel()
  let homeLab = HomeLabAppBridge()
  private let overlay = SkydiveOverlayController()
  private let keys = SkydiveKeychainStore()
  private var session: SkydiveCoordinator?
  private var startup: Task<Void, Never>?
  private var stopping: Task<Void, Never>?
  private var saved = Set<SkydiveVoiceProvider>()
  private let defaults = UserDefaults.standard

  private weak var targetStore: SessionStore?
  private var targetThread: UUID?
  private var hotKey: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var preview: Task<Void, Never>?
  private var jobs: Task<Void, Never>?

  func bind(store: SessionStore, threadID: UUID, available: Bool) {
    homeLab.bind(store, threadID: available ? threadID : nil)
    targetStore = store
    targetThread = available ? threadID : nil
    updateHotKey()
  }

  func unbind(threadID: UUID) {
    if targetThread == threadID { targetThread = nil; homeLab.bind(nil, threadID: nil); updateHotKey() }
  }

  private func unregister() {
    if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
    if let handler { RemoveEventHandler(handler); self.handler = nil }
  }

  private func updateHotKey() {
    guard model.globalHotkeyEnabled, targetThread != nil || model.isSessionActive else { unregister(); return }
    guard hotKey == nil else { return }
    var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let target = GetApplicationEventTarget()
    let installed = InstallEventHandler(target, { _, event, _ in
      var id = EventHotKeyID()
      guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
        id.signature == 0x534B5944, id.id == 1 else { return OSStatus(eventNotHandledErr) }
      Task { @MainActor in SkydiveAppBridge.shared.triggerHotKey() }
      return noErr
    }, 1, &type, nil, &handler)
    guard installed == noErr, RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey),
      EventHotKeyID(signature: 0x534B5944, id: 1), target, 0, &hotKey) == noErr else {
      unregister()
      model.errorMessage = "无法注册 ⌥Space，请检查快捷键冲突"
      return
    }
  }

  private func triggerHotKey() {
    guard hotKey != nil else { return }
    if model.canvasVisible { stop() }
    else if let targetStore, let targetThread { toggle(store: targetStore, threadID: targetThread) }
  }

  private func showPreview() {
    guard !model.isSessionActive, let screen = NSScreen.main else { return }
    preview?.cancel()
    let frame = SkydiveScreenCoordinates.quartzRect(fromAppKit: screen.visibleFrame)
    let rect = CGRect(x: frame.midX + min(310, frame.width * 0.23), y: frame.midY - 45, width: 120, height: 42)
    model.previewCanvasActive = true
    model.annotations = []
    model.cursorState = .init(position: CGPoint(x: frame.midX, y: frame.midY + 110))
    overlay.show(model: model)
    overlay.showAnnotation(.init(screenRect: rect, label: "实时屏幕标注示例", stepNumber: 1,
      style: .callout, expiresAt: Date().addingTimeInterval(4)))
    preview = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled else { return }
      self?.overlay.animateCursor(to: CGPoint(x: rect.midX, y: rect.midY), label: "Loki", isClick: true)
      try? await Task.sleep(for: .milliseconds(3750))
      if !Task.isCancelled { self?.stop() }
    }
  }

  private func syncJobs() {
    let badges: [SkydiveBackgroundJobBadge] = session?.backgroundJobs.map {
      .init(id: $0.id, title: String($0.prompt.prefix(50)), status: $0.status.rawValue)
    } ?? []
    if badges != model.backgroundJobs { model.backgroundJobs = badges }
  }

  private init() {
    if let data = defaults.data(forKey: "skydive.voice"),
      let config = try? JSONDecoder().decode(SkydiveVoiceConfig.self, from: data) {
      model.activeBackend = .init(rawValue: config.provider.rawValue) ?? .localSpeech
      model.openAIModel = config.openAIModel
      model.geminiModel = config.geminiModel
      model.controlMode = .init(rawValue: config.controlModeRaw) ?? .fullControl
      model.globalHotkeyEnabled = config.globalHotkeyEnabled
      model.showScreenBorder = config.showScreenBorder
      model.showAnimatedCursor = config.showAnimatedCursor
      model.scopedBundleID = config.scopedBundleID
    }
    model.mouseTakeoverEnabled = defaults.object(forKey: "skydive.mouse") as? Bool ?? true
    model.doubleEscStopEnabled = defaults.object(forKey: "skydive.escape") as? Bool ?? true
    model.onRefreshApps = { [weak self] in
      self?.model.availableApps = MacRunningAppsProbe.listUserApps().map { .init(id: $0.bundleID, name: $0.name) }
    }
    model.onSetControlMode = { [weak self] mode in
      guard let session = self?.session, let value = SkydiveControlMode(rawValue: mode.rawValue) else { return }
      Task { await session.setControlMode(value) }
    }
    model.onStopBackgroundJob = { [weak self] id in self?.session?.cancelJob(id); self?.syncJobs() }
    model.onPreviewCanvasDemo = { [weak self] in self?.showPreview() }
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
      openAIModel: model.openAIModel, geminiModel: model.geminiModel,
      controlModeRaw: model.controlMode.rawValue,
      globalHotkeyEnabled: model.globalHotkeyEnabled, showScreenBorder: model.showScreenBorder,
      showAnimatedCursor: model.showAnimatedCursor, scopedBundleID: model.scopedBundleID)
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
      updateHotKey()
      if let session { Task { await session.setScope(model.scopedBundleID) } }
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
    if model.previewCanvasActive { stop() }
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
        coordinator.cursor = { [weak self] glide in
          self?.overlay.animateCursor(to: glide.to, label: glide.actionLabel, isClick: glide.isClick)
        }
        coordinator.annotation = { [weak self] mark in
          let r = mark.rect
          self?.overlay.showAnnotation(.init(id: mark.id,
            screenRect: CGRect(x: r[0], y: r[1], width: r[2]-r[0], height: r[3]-r[1]),
            label: mark.label, stepNumber: mark.stepNumber, style: .init(rawValue: mark.style.rawValue) ?? .callout,
            expiresAt: Date().addingTimeInterval(mark.ttlSeconds)))
        }
        coordinator.pulse = { [weak self] rect, label in
          self?.overlay.flashActionPulse(.init(screenRect: rect, label: label))
        }
        try await coordinator.start(excluding: overlay.excludedWindowIDs,
          mouse: model.mouseTakeoverEnabled, escape: model.doubleEscStopEnabled)
        try Task.checkCancellation()
        jobs = Task { [weak self] in
          while !Task.isCancelled {
            self?.syncJobs()
            try? await Task.sleep(for: .seconds(1))
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        model.phase = .error
        switch error {
        case VoiceError.missingKey: model.errorMessage = "请在实时语音设置中保存密钥"
        case VoiceError.speechUnavailable: model.errorMessage = "本机语音识别不可用，请检查权限与语言包"
        case VoiceError.invalidPayload: model.errorMessage = "请在未归档的单聊中启动实时语音"
        default: model.errorMessage = "无法连接，请检查语音设置与系统权限"
        }
      }
    }
  }

  private func sync() {
    guard let session, model.isSessionActive else { return }
    let phase = SkydivePhase(rawValue: session.phase.rawValue) ?? .error
    if model.phase != phase { model.phase = phase }
    if model.isMuted != session.isMuted { model.isMuted = session.isMuted }
    let controlMode = SkydiveControlModeChoice(rawValue: session.controlMode.rawValue) ?? .fullControl
    if model.controlMode != controlMode { model.controlMode = controlMode }
    if session.phase == .humanHeld && (!model.annotations.isEmpty || model.cursorState != nil) { model.annotations = []; model.cursorState = nil }
    model.audioMeter.update(mic: session.microphone, speaker: session.speaker)
    if model.userCaption != session.userCaption { model.userCaption = session.userCaption }
    if model.agentCaption != session.agentCaption { model.agentCaption = session.agentCaption }
    if model.errorMessage != session.errorMessage { model.errorMessage = session.errorMessage }
    let pending: SkydiveConfirmRequest? = session.pending.map {
      .init(id: $0.actionID, riskCategory: .init(rawValue: $0.riskCategory.rawValue) ?? .security,
        targetLabel: $0.targetLabel, summary: $0.summary, amountOrRecipient: $0.amountOrRecipient,
        expiresAt: $0.expiresAt)
    }
    if pending != model.pendingConfirmation { model.pendingConfirmation = pending }
  }

  var needsShutdown: Bool { homeLab.needsShutdown || model.canvasVisible || hotKey != nil || stopping != nil }

  private func stop() {
    guard model.canvasVisible else { return }
    preview?.cancel()
    preview = nil
    model.previewCanvasActive = false
    model.cursorState = nil
    model.annotations = []
    model.activePulse = nil
    overlay.hide()
    guard model.isSessionActive else { return }
    jobs?.cancel()
    jobs = nil
    model.audioMeter.update(mic: 0, speaker: 0)
    model.backgroundJobs = []
    startup?.cancel()
    model.isSessionActive = false
    model.pendingConfirmation = nil
    model.phase = .idle
    updateHotKey()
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
    unregister()
    await homeLab.shutdown()
    await stopping?.value
  }
}
