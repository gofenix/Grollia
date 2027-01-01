import LokiCore
import SwiftUI

struct AppConnectionsSheet: View {
  var currentRuntime: RuntimeKind? = nil
  private let piClient = PiConnections()
  private let claudeClient = ClaudeConnections()
  @Environment(\.dismiss) private var dismiss
  @State private var configuration: PiConnections.Configuration?
  @State private var states: [String: PiConnections.Status] = [:]
  @State private var query = ""
  @State private var category: PiConnector.Category?
  @State private var showingPlugins = false
  @State private var adding = false
  @State private var name = ""
  @State private var endpoint = ""
  @State private var pendingDisconnect: PiConnector?
  @State private var operation: Task<Void, Never>?
  @State private var connecting: PiConnector?
  @State private var checking = false
  @State private var error: String?

  private var usesClaude: Bool { currentRuntime == .claude }
  private var managesConnections: Bool { usesClaude || currentRuntime == nil || currentRuntime == .pi }
  private var busy: Bool { operation != nil || checking }

  private var filtered: [PiConnector] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let saved = configuration?.apps ?? []
    let apps = showingPlugins ? saved : PiConnector.catalog + saved.filter { $0.category == .custom }
    return apps.filter {
      (showingPlugins || category == nil || $0.category == category)
        && (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q)
          || $0.detail.localizedCaseInsensitiveContains(q))
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      header
      Text(connectionScope).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
      if adding {
        customForm
      } else {
        browser
      }
    }
    .padding(24).frame(width: 640, height: 510)
    .background(Theme.Palette.canvas)
    .task { await refresh() }
    .onDisappear { operation?.cancel() }
    .confirmationDialog("断开与 \(pendingDisconnect?.name ?? "此应用") 的连接？",
      isPresented: Binding(get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }),
      presenting: pendingDisconnect
    ) { app in
      Button("断开连接", role: .destructive) { updateConnection(app, connecting: false) }
    } message: { _ in
      Text(usesClaude
        ? "将从本机 Claude Code 的 MCP 配置中移除此连接。进行中的任务仍可继续完成。"
        : "将移除此连接并清除本机保存的 Pi 登录凭据。进行中的任务仍可继续完成。")
    }
  }

  private var connectionScope: String {
    switch currentRuntime {
    case .claude:
      return "这些连接器写入本机 Claude Code 的用户级 MCP 配置，当前 Claude Bot 下一次对话即可使用。若服务需要登录，请在 Claude 首次调用时完成授权。"
    case .pi, .none:
      return "这些连接器由这台 Mac 上的 Pi Bot 共用，可在 Pi 后台任务中使用。"
    case .opencode:
      return "OpenCode 的 MCP 连接请通过 opencode mcp 管理。切换到 Claude Code 或 Pi 后可在此管理。"
    case .agy:
      return "Antigravity 的 MCP 连接请通过 agy mcp 管理。切换到 Claude Code 或 Pi 后可在此管理。"
    case .local:
      return "本地模型仅支持文字单聊，不使用应用连接。"
    case .codex:
      return "当前运行时不使用这些连接器。切换到 Claude Code 或 Pi 后可在此管理。"
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      if showingPlugins || adding {
        Button("返回", systemImage: "chevron.left") {
          error = nil
          if adding { adding = false } else { showingPlugins = false; query = "" }
        }
        .labelStyle(.iconOnly).buttonStyle(QuietChipStyle()).help("返回").disabled(operation != nil)
      }
      Text(adding ? "添加自定义连接器" : showingPlugins ? "已连接的应用" : "应用连接").font(Theme.Typography.h1)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if !showingPlugins && !adding {
        Button("已连接应用", systemImage: "square.stack") {
          showingPlugins = true
          query = ""
        }
        .buttonStyle(QuietChipStyle())
      }
      CloseCircleButton { dismiss() }
    }
  }

  private var browser: some View {
    let apps = filtered
    let groups = Dictionary(grouping: apps, by: \.category)
    return VStack(alignment: .leading, spacing: 12) {
      SearchField(iconFont: Theme.Typography.body) {
        TextField(showingPlugins ? "搜索已连接应用" : "搜索应用", text: $query)
          .accessibilityIdentifier("connector.search")
        if !query.isEmpty {
          Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
      }
      .font(Theme.Typography.body).padding(10)
      .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 9)).gHairlineBorder(9)

      if !showingPlugins {
        HStack(spacing: 8) {
          filterPill("全部", for: nil)
          filterPill("效率办公", for: .productivity)
          filterPill("开发工具", for: .developerTools)
          if configuration?.apps.contains(where: { $0.category == .custom }) == true {
            filterPill("自定义", for: .custom)
          }
        }
      }

      if let connecting {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("正在连接 \(connecting.name)… 如有提示，请在浏览器中完成登录。").font(Theme.Typography.meta)
          Spacer()
          Button("取消连接") { operation?.cancel() }.buttonStyle(QuietChipStyle())
        }
      }
      if let error { errorLine(error) }

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          if apps.isEmpty {
            Text(query.isEmpty ? "暂无已连接应用。请选择上方应用或添加自定义连接器。" : "没有匹配的应用。")
              .foregroundStyle(Theme.Palette.textSecondary).frame(maxWidth: .infinity)
              .padding(.vertical, 40)
          }
          ForEach(PiConnector.Category.allCases, id: \.self) { group in
            if let apps = groups[group] {
              VStack(alignment: .leading, spacing: 0) {
                if !showingPlugins {
                  Text(group.rawValue).font(Theme.Typography.h3)
                    .accessibilityAddTraits(.isHeader).padding(.bottom, 3)
                }
                ForEach(apps) { app in
                  connectorRow(app)
                  if app.id != apps.last?.id { Hairline() }
                }
              }
            }
          }
        }
        .padding(.trailing, 4)
      }
      Hairline()
      HStack(spacing: 10) {
        Button("添加自定义连接器", systemImage: "plus") { name = ""; endpoint = ""; error = nil; adding = true }
        .buttonStyle(QuietChipStyle()).disabled(busy)
        Spacer()
        if showingPlugins && checking {
          ProgressView().controlSize(.small).accessibilityLabel("正在检查连接状态")
        }
        if showingPlugins && configuration?.allowsStatusCheck == true {
          Button("刷新", systemImage: "arrow.clockwise") {
            operation = Task { await refresh(); operation = nil }
          }
          .buttonStyle(QuietChipStyle()).disabled(busy || configuration?.apps.isEmpty != false)
        }
      }
      Text(usesClaude
        ? "连接配置保存在本机 ~/.claude.json，由 Claude Code Bot 共用。"
        : "连接配置保存在这台 Mac 的 Pi 配置中，新建任务时可由 Pi Bot 使用。")
        .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
      if !managesConnections {
        Text("切换运行时到 Claude Code 或 Pi 后才能添加连接。").font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
      }
    }
  }

  private func filterPill(_ title: String, for option: PiConnector.Category?) -> some View {
    let selected = category == option
    return Button { category = option } label: {
      Text(title).font(Theme.Typography.metaMedium)
        .foregroundStyle(selected ? Theme.Palette.actionGlyph : Theme.Palette.textSecondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(selected ? Theme.Palette.actionFill : Theme.Palette.surface, in: Capsule())
        .overlay {
          if !selected { Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5) }
        }
        .contentShape(Capsule())
    }
    .buttonStyle(QuietHoverStyle(radius: 999))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .gAnimation(Theme.Motion.snappy, value: selected)
  }

  private func connectorRow(_ app: PiConnector) -> some View {
    let saved = configuration?.apps.contains(app) == true
    let state = saved ? (states[app.id] ?? .configured) : nil
    return ConnectorHoverRow {
      FeatureGlyph(symbol: app.symbol, color: connectorColor(app), size: 33)
      VStack(alignment: .leading, spacing: 3) {
        Text(app.name).font(Theme.Typography.metaMedium)
        Text(app.detail).font(Theme.Typography.meta).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      if let state {
        Text(statusLabel(state)).font(Theme.Typography.meta).foregroundStyle(state == .connected ? Theme.Palette.byline(.moss) : Theme.Palette.textSecondary)
      }
      if state.map(isSettled) != true {
        let title = saved ? "重新连接" : "连接"
        Button(title) { updateConnection(app) }
          .buttonStyle(QuietChipStyle()).accessibilityLabel("\(title) \(app.name)").disabled(busy)
      }
      if saved {
        Menu {
          Button("断开连接…", systemImage: "link.badge.minus") { pendingDisconnect = app }
        } label: {
          Label("管理 \(app.name)", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("管理 \(app.name)").disabled(busy)
      }
    }
  }

  private func connectorColor(_ app: PiConnector) -> AvatarColor {
    switch app.id {
    case "iori-linear": .violet
    case "iori-notion": .sky
    case "iori-sentry": .coral
    case "iori-cloudflare-docs": .orange
    default: .teal
    }
  }

  private struct ConnectorHoverRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
      HStack(spacing: 12, content: content)
        .padding(.horizontal, 7).padding(.vertical, 8)
        .background(hovered ? Theme.Palette.rowHover : .clear,
          in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow, style: .continuous))
        .onHover { hovered = $0 }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovered)
    }
  }

  private var customForm: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(usesClaude
        ? "为 Claude Code 添加远程 MCP 服务器。若服务需要授权，请在 Claude 首次调用时完成登录。"
        : "为 Pi 添加远程 MCP 服务器。若服务需要授权，Loki 会打开服务方的登录页面。")
        .font(Theme.Typography.meta).foregroundStyle(.secondary)
      formField("名称", placeholder: "名称", value: $name, label: "连接器名称")
      formField("MCP 服务器 URL", placeholder: "https://example.com/mcp",
        value: $endpoint, label: "MCP 服务器 URL")
      if let error { errorLine(error) }
      Spacer()
      HStack {
        Spacer()
        Button("取消") { adding = false; error = nil }
          .buttonStyle(QuietChipStyle())
        Button("连接", action: addCustomConnector)
          .buttonStyle(PrimaryButtonStyle(compact: true))
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || endpoint.isEmpty)
      }
    }
  }

  private func formField(_ title: String, placeholder: String, value: Binding<String>, label: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(Theme.Typography.metaMedium)
      TextField(placeholder, text: value).labelsHidden().accessibilityLabel(label)
    }
  }

  private func addCustomConnector() {
    do {
      let candidate = try PiConnector.custom(name: name, endpoint: endpoint)
      let app = configuration?.apps.first { $0.endpoint == candidate.endpoint }
        ?? PiConnector.catalog.first { $0.endpoint == candidate.endpoint } ?? candidate
      adding = false
      query = ""
      if states[app.id].map(isSettled) != true { updateConnection(app) }
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func errorLine(_ message: String) -> some View {
    Label(message, systemImage: "exclamationmark.circle").font(Theme.Typography.meta)
      .foregroundStyle(Theme.Palette.danger)
  }

  private func statusLabel(_ state: PiConnections.Status) -> String {
    switch state {
    case .configured: "已配置"
    case .connected: "已连接"
    case .needsSignIn: "需要登录"
    case .unavailable: "不可用"
    }
  }

  private func isSettled(_ state: PiConnections.Status) -> Bool {
    state == .connected || (state == .configured && configuration?.allowsStatusCheck == false)
  }

  private func refresh() async {
    guard !checking else { return }
    checking = true
    error = nil
    defer { checking = false }
    guard managesConnections else {
      configuration = nil
      states = [:]
      return
    }
    do {
      configuration = try readConfiguration()
      states = usesClaude ? try await claudeClient.statuses() : try await piClient.statuses()
      configuration = try readConfiguration()
    } catch where !(error is CancellationError) {
      states = [:]
      self.error = error.localizedDescription
    } catch {}
  }

  private func updateConnection(_ app: PiConnector, connecting shouldConnect: Bool = true) {
    guard managesConnections, !busy else { return }
    error = nil
    connecting = shouldConnect ? app : nil
    operation = Task {
      defer {
        connecting = nil
        operation = nil
        if !shouldConnect { states[app.id] = nil }
      }
      do {
        if shouldConnect {
          if usesClaude { try await claudeClient.connect(app) }
          else { try await piClient.connect(app) }
          configuration = try readConfiguration()
          states[app.id] = usesClaude ? .configured : .connected
          if app.category == .custom { category = nil }
        } else {
          if usesClaude { try await claudeClient.disconnect(app) }
          else { try await piClient.disconnect(app) }
          configuration = try readConfiguration()
        }
      } catch {
        configuration = try? readConfiguration()
        let cancelled = error is CancellationError
        if shouldConnect { states[app.id] = cancelled ? .configured : .unavailable }
        if !cancelled { self.error = error.localizedDescription }
      }
    }
  }

  private func readConfiguration() throws -> PiConnections.Configuration {
    usesClaude ? try claudeClient.configuration() : try piClient.configuration()
  }


}

#Preview {
  AppConnectionsSheet()
}
