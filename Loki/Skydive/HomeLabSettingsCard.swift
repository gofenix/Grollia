import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import LokiCore
import SwiftUI

enum HomeLabState: Equatable, Sendable {
  case stopped
  case starting
  case running(urls: [String])
  case error(String)
}

struct HomeLabPeerItem: Identifiable, Equatable, Sendable {
  var id: String
  var name: String
  var kind: String
  var online: Bool
  var capabilities: [String]
}

@MainActor @Observable
final class HomeLabViewModel {
  var enabled = false
  var port = 4780
  var state: HomeLabState = .stopped
  var pairCode: String?
  var pairQRPayload: String?
  var pairExpiresAt: Date?
  var peers: [HomeLabPeerItem] = []
  var bots: [HomeLabBot] = []
  var shared = [String: Bool]()
  var onShare: (HomeLabBot, Bool) -> Void = { _, _ in }
  var errorMessage: String?

  var onToggleEnabled: (Bool) -> Void = { _ in }
  var onStartPairing: () -> Void = {}
  var onRevokePeer: (String) -> Void = { _ in }
  var onEmergencyStopPeer: (String) -> Void = { _ in }
  var onRefresh: () -> Void = {}

  init(
    enabled: Bool = false,
    port: Int = 4780,
    state: HomeLabState = .stopped,
    pairCode: String? = nil,
    pairQRPayload: String? = nil,
    pairExpiresAt: Date? = nil,
    peers: [HomeLabPeerItem] = [],
    errorMessage: String? = nil,
    onToggleEnabled: @escaping (Bool) -> Void = { _ in },
    onStartPairing: @escaping () -> Void = {},
    onRevokePeer: @escaping (String) -> Void = { _ in },
    onEmergencyStopPeer: @escaping (String) -> Void = { _ in },
    onRefresh: @escaping () -> Void = {}
  ) {
    self.enabled = enabled
    self.port = port
    self.state = state
    self.pairCode = pairCode
    self.pairQRPayload = pairQRPayload
    self.pairExpiresAt = pairExpiresAt
    self.peers = peers
    self.errorMessage = errorMessage
    self.onToggleEnabled = onToggleEnabled
    self.onStartPairing = onStartPairing
    self.onRevokePeer = onRevokePeer
    self.onEmergencyStopPeer = onEmergencyStopPeer
    self.onRefresh = onRefresh
  }
}

struct HomeLabSettingsCard: View {
  @Bindable var model: HomeLabViewModel
  @State private var copiedToken: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Section {
        headerToggle
        if model.enabled { statusRow }
        if let message = resolvedError, !message.isEmpty {
          Text(message)
            .font(.system(size: 11))
            .foregroundStyle(Theme.Palette.danger)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }

      }

      if isRunning {
        Section {
          VStack(alignment: .leading, spacing: 8) {
            if model.bots.isEmpty {
              Text("先创建一个 Bot 以共享对话").foregroundStyle(Theme.Palette.textSecondary)
            }
            ForEach(model.bots) { bot in
              Toggle(isOn: Binding(get: { model.shared[bot.id.uuidString] == bot.local },
                set: { model.onShare(bot, $0) })) {
                HStack(spacing: 8) {
                  Text(bot.title).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                  if bot.local { Text("本地模型").font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary) }
                }
              }
              .toggleStyle(.switch)
              .accessibilityLabel("共享 " + bot.title)
            }
          }
          .font(.system(size: 13))
          .padding(.horizontal, 12)
          .padding(.vertical, 4)
        } header: {
          Text("共享给已配对设备").font(.headline)
        } footer: {
          Text("仅同步勾选的对话。本地模型与云端记录分别授权、互不混用。")
            .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
        }
        Section {
          pairingBlock
        } header: {
          Text("手机配对").font(.headline)
        } footer: {
          Text("在手机上输入这台 Mac 的地址和 6 位配对码。配对码仅在有效期内可用。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }

        Section {
          peersBlock
        } header: {
          HStack {
            Text("已配对设备").font(.headline)
            Spacer(minLength: 0)
            Button("刷新") {
              Theme.Haptics.tap()
              model.onRefresh()
            }
            .buttonStyle(.borderless)
            .font(Theme.Typography.meta)
          }
        } footer: {
          Text("急停只打断该设备当前操控。移除后需重新配对才能连回。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
      }
    }
    .toggleStyle(.switch)
    .controlSize(.small)
    .onAppear { model.onRefresh() }
  }

  private var headerToggle: some View {
    Toggle(isOn: enabledBinding) {
      VStack(alignment: .leading, spacing: 4) {
        Text("允许手机连接")
          .font(.system(size: 13))
          .foregroundStyle(Theme.Palette.textPrimary)
        Text("请保持 Mac 唤醒、Loki 运行，并让手机和 Mac 连接到同一网络。关闭聊天窗口不会中断连接。")
          .font(.system(size: 11))
          .foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .disabled(model.state == .starting)
  }

  private var enabledBinding: Binding<Bool> {
    Binding(
      get: { model.enabled },
      set: { enabled in
        Theme.Haptics.tap()
        model.enabled = enabled
        model.onToggleEnabled(enabled)
      })
  }

  private var statusRow: some View {
    HStack(alignment: .center, spacing: 8) {
      Circle()
        .fill(statusDot)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(statusTitle)
          .font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textPrimary)
        Text(statusDetail)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
          .lineLimit(2)
          .textSelection(.enabled)
      }
      Spacer(minLength: 0)
      if let copyValue = copyableAddress {
        Button(copiedToken == copyValue ? "已复制" : "复制") {
          copy(copyValue)
        }
        .buttonStyle(.borderless)
        .font(Theme.Typography.meta)
        .help("复制本机可连地址")
        .accessibilityLabel("复制本机可连地址")
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(Theme.Palette.surface, in: Capsule())
    .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(statusTitle)，\(statusDetail)")
  }

  @ViewBuilder private var pairingBlock: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Button("生成手机配对码") {
          Theme.Haptics.tap()
          model.onStartPairing()
        }
        .buttonStyle(PrimaryButtonStyle(compact: true))
        .disabled(model.state == .starting)
        Spacer(minLength: 0)
      }

      if let payload = qrPayload {
        HStack(alignment: .center, spacing: 16) {
          HomeLabQRPlate(payload: payload)
          VStack(alignment: .leading, spacing: 8) {
            Text("配对码")
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
            HStack(spacing: 8) {
              Text(formattedPairCode)
                .font(.system(size: 20, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.Palette.textPrimary)
                .textSelection(.enabled)
                .accessibilityLabel("配对码 \(formattedPairCode)")
              if let code = model.pairCode, !code.isEmpty {
                Button(copiedToken == code ? "已复制" : "复制") {
                  copy(code)
                }
                .buttonStyle(.borderless)
                .font(Theme.Typography.meta)
                .accessibilityLabel("复制配对码")
              }
            }
            expiryLabel
          }
          Spacer(minLength: 0)
        }
      }
    }
    .padding(.vertical, 2)
  }

  @ViewBuilder private var expiryLabel: some View {
    if let expiresAt = model.pairExpiresAt {
      SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { timeline in
        let remaining = expiresAt.timeIntervalSince(timeline.date)
        Text(countdownLabel(remaining))
          .font(Theme.Typography.micro)
          .monospacedDigit()
          .foregroundStyle(remaining <= 10 ? Theme.Palette.danger : Theme.Palette.textTertiary)
      }
    } else if model.pairCode != nil {
      Text("配对码已生成")
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.textTertiary)
    }
  }

  @ViewBuilder private var peersBlock: some View {
    if model.peers.isEmpty {
      Text(isRunning ? "还没有已配对的设备" : "启动后可在此管理已配对设备")
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
    } else {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(model.peers) { peer in
          peerRow(peer)
        }
      }
    }
  }

  private func peerRow(_ peer: HomeLabPeerItem) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: peerSymbol(peer.kind))
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Text(peer.name)
            .font(.system(size: 13))
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
          Text(peer.online ? "在线" : "离线")
            .font(Theme.Typography.micro)
            .foregroundStyle(peer.online ? Theme.Palette.success : Theme.Palette.textTertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.Palette.surface, in: Capsule())
        }
        if !peer.capabilities.isEmpty {
          HStack(spacing: 4) {
            ForEach(Array(peer.capabilities.enumerated()), id: \.offset) { _, capability in
              Text(capabilityLabel(capability))
                .font(Theme.Typography.micro)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Theme.Palette.surface, in: Capsule())
                .gHairlineBorder(999)
            }
          }
        }
      }
      Spacer(minLength: 0)
      HStack(spacing: 8) {
        if peer.online {
          Button("急停") {
            Theme.Haptics.tap()
            model.onEmergencyStopPeer(peer.id)
          }
          .buttonStyle(PressableButtonStyle())
          .font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.onBubble)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(
            Theme.Palette.stopRed, in: RoundedRectangle(cornerRadius: 8, style: .continuous)
          )
          .help("立即停止该设备的操控")
          .accessibilityLabel("急停 \(peer.name)")
        }
        Button("移除") {
          Theme.Haptics.tap()
          model.onRevokePeer(peer.id)
        }
        .buttonStyle(.borderless)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .accessibilityLabel("移除 \(peer.name)")
      }
    }
    .accessibilityElement(children: .contain)
  }

  private var isRunning: Bool {
    if case .running = model.state { return true }
    return false
  }

  private var runningURLs: [String] {
    if case .running(let urls) = model.state { return urls.filter { !$0.isEmpty } }
    return []
  }

  private var resolvedError: String? {
    if let errorMessage = model.errorMessage, !errorMessage.isEmpty { return errorMessage }
    if case .error(let message) = model.state { return message }
    return nil
  }

  private var statusDot: Color {
    switch model.state {
    case .running: Theme.Palette.success
    case .starting: Theme.Palette.warning
    case .error: Theme.Palette.danger
    case .stopped: Theme.Palette.textTertiary
    }
  }

  private var statusTitle: String {
    switch model.state {
    case .running: "本机在线"
    case .starting: "正在启动"
    case .error: "无法启动"
    case .stopped: "未启动"
    }
  }

  private var statusDetail: String {
    switch model.state {
    case .running(let urls):
      let listed = urls.filter { !$0.isEmpty }
      if listed.isEmpty { return "端口 \(model.port)" }
      return listed.joined(separator: "  ·  ")
    case .starting:
      return "正在监听端口 \(model.port)"
    case .error(let message):
      return message
    case .stopped:
      return "未启动"
    }
  }

  private var copyableAddress: String? {
    guard isRunning else { return nil }
    if !runningURLs.isEmpty { return runningURLs.joined(separator: "\n") }
    return "127.0.0.1:\(model.port)"
  }

  private var qrPayload: String? {
    if let payload = model.pairQRPayload?.trimmingCharacters(in: .whitespacesAndNewlines),
      !payload.isEmpty
    {
      return payload
    }
    if let code = model.pairCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
      return code
    }
    return nil
  }

  private var formattedPairCode: String {
    let raw = (model.pairCode ?? "").filter(\.isNumber)
    guard raw.count == 6 else { return model.pairCode ?? "——————" }
    let split = raw.index(raw.startIndex, offsetBy: 3)
    return "\(raw[..<split]) \(raw[split...])"
  }

  private func countdownLabel(_ remaining: TimeInterval) -> String {
    let seconds = Int(remaining.rounded(.up))
    if seconds <= 0 { return "已过期" }
    let minutes = seconds / 60
    let rest = seconds % 60
    if minutes > 0 {
      return String(format: "还剩 %d:%02d", minutes, rest)
    }
    return "还剩 \(seconds) 秒"
  }

  private func peerSymbol(_ kind: String) -> String {
    switch kind {
    case "mac_desktop": "desktopcomputer"
    case "android_phone", "ios_phone": "iphone"
    default: "laptopcomputer"
    }
  }

  private func capabilityLabel(_ raw: String) -> String {
    switch raw {
    case "AX 树", "ax", "ax_tree", "accessibility", "axTree": "AX 树"
    case "对话同步", "chat", "conversation", "sync", "chat_sync": "对话同步"
    case "后台任务", "jobs", "tasks", "background", "background_jobs": "后台任务"
    default: raw
    }
  }

  private func copy(_ text: String) {
    guard !text.isEmpty else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    Theme.Haptics.tap()
    copiedToken = text
  }
}

/// Crisp QR with a fixed white quiet zone so dark mode never inverts the modules.
private struct HomeLabQRPlate: View {
  var payload: String
  @State private var image: NSImage?

  var body: some View {
    Group {
      if let image {
        Image(nsImage: image)
          .interpolation(.none)
          .antialiased(false)
          .resizable()
          .frame(width: 132, height: 132)
      } else {
        ProgressView()
          .controlSize(.small)
          .frame(width: 132, height: 132)
      }
    }
    .padding(12)
    .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .gHairlineBorder(10, color: Color.black.opacity(0.12))
    .accessibilityLabel("配对二维码")
    .onAppear { image = HomeLabQRCode.makeImage(payload: payload) }
    .onChange(of: payload) { _, next in
      image = HomeLabQRCode.makeImage(payload: next)
    }
  }
}

@MainActor
private enum HomeLabQRCode {
  private static let context = CIContext(options: [.useSoftwareRenderer: false])

  static func makeImage(payload: String, pixelBudget: CGFloat = 264) -> NSImage? {
    let data = Data(payload.utf8)
    guard !data.isEmpty else { return nil }
    let filter = CIFilter.qrCodeGenerator()
    filter.message = data
    filter.correctionLevel = "M"
    guard var modules = filter.outputImage else { return nil }
    modules = modules.samplingNearest()
    let moduleCount = modules.extent.width
    guard moduleCount > 0, moduleCount.isFinite else { return nil }
    let scale = max(1, floor(pixelBudget / moduleCount))
    let scaled = modules.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let bounds = scaled.extent.integral
    let white = CIImage(color: CIColor.white).cropped(to: bounds)
    let composed = scaled.composited(over: white)
    guard let cgImage = context.createCGImage(composed, from: bounds) else { return nil }
    return NSImage(
      cgImage: cgImage, size: NSSize(width: bounds.width, height: bounds.height))
  }
}
