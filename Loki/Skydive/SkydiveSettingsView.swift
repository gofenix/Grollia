import AppKit
import SwiftUI

struct SkydiveSettingsView: View {
  @Bindable var model: SkydiveViewModel


  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        if let error = model.errorMessage { Text(error).foregroundStyle(.secondary) }

        Section {
          Picker("语音后端", selection: $model.activeBackend) {
            ForEach(SkydiveBackendChoice.allCases) { choice in
              Text(choice.title).tag(choice)
            }
          }
          .pickerStyle(.menu)
          .onChange(of: model.activeBackend) { _, _ in model.saveSettings() }

          if model.activeBackend == .openAIRealtime {
            TextField("模型", text: $model.openAIModel)
              .onSubmit { model.saveSettings() }
            keyRow(
              title: "OpenAI 密钥", saved: model.openAIKeySaved, input: $model.openAIKeyInput,
              onClear: { model.clearOpenAIKey() })
          } else if model.activeBackend == .geminiLive {
            TextField("模型", text: $model.geminiModel)
              .onSubmit { model.saveSettings() }
            keyRow(
              title: "Gemini 密钥", saved: model.geminiKeySaved, input: $model.geminiKeyInput,
              onClear: { model.clearGeminiKey() })
          } else {
            Text("使用本机语音识别与合成，无需填写 API Key。")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }

          HStack {
            Toggle("本机快速指令", isOn: $model.fastPathEnabled)
              .onChange(of: model.fastPathEnabled) { _, _ in model.saveSettings() }
            Spacer(minLength: 0)
            Button("保存") {
              Theme.Haptics.tap()
              model.saveSettings()
            }
            .buttonStyle(PrimaryButtonStyle(compact: true))
          }
        } header: {
          Text("实时语音模式").font(.headline)
        } footer: {
          Text("云端模式会将语音和屏幕内容发送至所选服务。密钥保存在本机钥匙串。设置在下次启动语音时生效。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }

        Section {
          Picker("操控模式", selection: $model.controlMode) {
            ForEach(SkydiveControlModeChoice.allCases) { choice in
              Text(choice.title).tag(choice)
            }
          }
          .pickerStyle(.menu)
          .onChange(of: model.controlMode) { _, mode in
            model.onSetControlMode(mode)
            model.saveSettings()
          }

          Picker("隐私范围", selection: scopeSelection) {
            Text("整个屏幕").tag("")
            ForEach(model.availableApps) { app in
              Text(app.name).tag(app.id)
            }
          }
          .pickerStyle(.menu)
          .onChange(of: model.scopedBundleID) { _, _ in model.saveSettings() }

          Toggle(isOn: $model.globalHotkeyEnabled) {
            VStack(alignment: .leading, spacing: 4) {
              Text("⌥Space 全局快捷键")
                .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
              Text("随时唤起或隐藏 Skydive 浮层。")
                .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .toggleStyle(.switch)
          .onChange(of: model.globalHotkeyEnabled) { _, _ in model.saveSettings() }

          Toggle(isOn: overlayChromeEnabled) {
            VStack(alignment: .leading, spacing: 4) {
              Text("屏幕边缘光晕与 AI 光标")
                .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
              Text("会话进行时显示内缘光晕；全权操控时显示平滑移动的 Loki 光标。")
                .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .toggleStyle(.switch)

          HStack {
            Spacer(minLength: 0)
            Button("预览浮层与标注") {
              Theme.Haptics.tap()
              model.previewCanvasDemo()
            }
            .buttonStyle(PrimaryButtonStyle(compact: true))
            .disabled(model.isSessionActive)
          }
        } header: {
          Text("操控模式与隐私范围").font(.headline)
        } footer: {
          Text("后台模式不移动真实指针。仅标注指导只画出步骤，不执行点击。范围限定后，Skydive 只观察所选应用。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }

        Section {
          Toggle(isOn: $model.mouseTakeoverEnabled) {
            VStack(alignment: .leading, spacing: 4) {
              Text("移动鼠标自动接管（250ms）")
                .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
              Text("检测到你移动指针后，立刻暂停自动操作。")
                .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .toggleStyle(.switch)
          .onChange(of: model.mouseTakeoverEnabled) { _, _ in model.saveSettings() }

          Toggle(isOn: $model.doubleEscStopEnabled) {
            VStack(alignment: .leading, spacing: 4) {
              Text("双按 Esc 急停（500ms）")
                .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
              Text("连续两次按下 Esc 即暂停操作，需手动继续。")
                .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .toggleStyle(.switch)
          .onChange(of: model.doubleEscStopEnabled) { _, _ in model.saveSettings() }
        } header: {
          Text("物理接管与急停").font(.headline)
        } footer: {
          Text("支付、删除和发送操作需要确认，目标变化时自动取消。密码和验证码等敏感操作会被拦截。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }

        Section {
          LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            ForEach(model.permissions) { item in permissionRow(item) }
          }
        } header: {
          Text("系统权限状态").font(.headline)
        } footer: {
          Text("缺少任一权限时，Skydive 无法完整听取、观察或操作这台 Mac。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 12)
      .toggleStyle(.switch)
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onAppear {
      model.refreshPermissions()
      model.refreshApps()
    }
    .onDisappear { if model.previewCanvasActive { model.stopSession() } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      model.refreshPermissions()
      model.refreshApps()
    }
  }

  private var scopeSelection: Binding<String> {
    Binding(
      get: { model.scopedBundleID ?? "" },
      set: { model.scopedBundleID = $0.isEmpty ? nil : $0 })
  }

  private var overlayChromeEnabled: Binding<Bool> {
    Binding(
      get: { model.showScreenBorder && model.showAnimatedCursor },
      set: { enabled in
        model.showScreenBorder = enabled
        model.showAnimatedCursor = enabled
        model.saveSettings()
      })
  }

  private func keyRow(
    title: String, saved: Bool, input: Binding<String>, onClear: @escaping () -> Void
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text(title).font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
        Spacer(minLength: 0)
        Text(saved ? "已保存" : "未保存")
          .font(Theme.Typography.micro)
          .foregroundStyle(saved ? Theme.Palette.success : Theme.Palette.textTertiary)
          .padding(.horizontal, 7).padding(.vertical, 3)
          .background(Theme.Palette.surface, in: Capsule())
      }
      SecureField(saved ? "已保存在钥匙串，输入可替换" : "粘贴 API Key", text: input)
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        if saved {
          Button("清除") {
            Theme.Haptics.tap()
            onClear()
          }
          .buttonStyle(.borderless)
          .font(Theme.Typography.meta)
        }
      }
    }
    .padding(.vertical, 2)
  }

  private func permissionRow(_ item: SkydivePermissionItem) -> some View {
    HStack(alignment: .center, spacing: 10) {
      Circle()
        .fill(item.granted ? Theme.Palette.success : Theme.Palette.warning)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.title)
          .font(.system(size: 13)).foregroundStyle(Theme.Palette.textPrimary)
        Text(item.granted ? "已授权 · \(item.detail)" : "未授权 · \(item.detail)")
          .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
      }
      Spacer(minLength: 0)
      if !item.granted {
        Button("前往设置") { openSettings(item) }
          .buttonStyle(.borderless)
          .font(Theme.Typography.meta)
          .disabled(item.settingsURL == nil)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(item.title)，\(item.granted ? "已授权" : "未授权")")
  }

  private func openSettings(_ item: SkydivePermissionItem) {
    var urls: [URL] = []
    if let primary = item.settingsURL { urls.append(primary) }
    let pane: String? = switch item.id {
    case SkydivePermissionItem.microphoneID: "Microphone"
    case SkydivePermissionItem.speechRecognitionID: "SpeechRecognition"
    case SkydivePermissionItem.screenRecordingID: "ScreenCapture"
    case SkydivePermissionItem.accessibilityID: "Accessibility"
    default: nil
    }
    if let pane {
      for raw in [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_\(pane)",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)",
      ] {
        if let url = URL(string: raw), !urls.contains(url) { urls.append(url) }
      }
    }
    for url in urls where NSWorkspace.shared.open(url) { return }
  }
}
