import IoriCore
import SwiftUI

struct AppConnectionsSheet: View {
  var currentRuntime: RuntimeKind? = nil
  private let client = PiConnections()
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
      Text(connectionScope)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
      if adding {
        customForm
      } else {
        browser
      }
    }
    .padding(24)
    .frame(width: 640, height: 510)
    .background(Theme.Palette.canvas)
    .task { await refresh() }
    .onDisappear { operation?.cancel() }
    .confirmationDialog("断开与 \(pendingDisconnect?.name ?? "此应用") 的连接？",
      isPresented: Binding(get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }),
      presenting: pendingDisconnect
    ) { app in
      Button("断开连接", role: .destructive) { disconnect(app) }
    } message: { _ in
      Text("将移除此连接并清除本机保存的 Pi 登录凭据。进行中的任务仍可继续完成。")
    }
  }

  private var connectionScope: String {
    if let currentRuntime, currentRuntime != .pi {
      return "这些连接器是这台 Mac 上 Pi 的共用配置，当前运行时不使用它们。"
    }
    return "这些连接器由这台 Mac 上的 Pi Bot 共用，可在 Pi 后台任务中使用。"
  }

  private var header: some View {
    HStack(spacing: 10) {
      if showingPlugins || adding {
        Button("返回", systemImage: "chevron.left") {
          error = nil
          if adding { adding = false } else { showingPlugins = false; query = "" }
        }
        .labelStyle(.iconOnly)
        .help("返回")
        .disabled(operation != nil)
      }
      Text(adding ? "添加自定义连接器" : showingPlugins ? "已连接的应用" : "应用连接")
        .font(Theme.Typography.h1)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if !showingPlugins && !adding {
        Button("已连接应用", systemImage: "square.stack") {
          showingPlugins = true
          query = ""
        }
      }
      Button("关闭", systemImage: "xmark") { dismiss() }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .keyboardShortcut(.cancelAction)
        .help("关闭")
    }
  }

  private var browser: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(showingPlugins ? "搜索已连接应用" : "搜索应用", text: $query)
          .textFieldStyle(.plain)
          .accessibilityIdentifier("connector.search")
        if !query.isEmpty {
          Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
      }
      .font(Theme.Typography.body)
      .padding(10)
      .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 9))
      .gHairlineBorder(9)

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
          Text("正在连接 \(connecting.name)… 如有提示，请在浏览器中完成登录。")
            .font(Theme.Typography.meta)
          Spacer()
          Button("取消连接") { operation?.cancel() }
        }
      }
      if let error { errorLine(error) }

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          if filtered.isEmpty {
            Text(query.isEmpty ? "暂无已连接应用。请选择上方应用或添加自定义连接器。" : "没有匹配的应用。")
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 40)
          }
          ForEach(PiConnector.Category.allCases, id: \.self) { group in
            let apps = filtered.filter { $0.category == group }
            if !apps.isEmpty {
              VStack(alignment: .leading, spacing: 0) {
                if !showingPlugins {
                  Text(group.rawValue).font(Theme.Typography.h3)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 3)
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
        Button("添加自定义连接器", systemImage: "plus") {
          name = ""; endpoint = ""; error = nil; adding = true
        }
        .disabled(operation != nil || checking)
        Spacer()
        if showingPlugins && checking {
          ProgressView().controlSize(.small).accessibilityLabel("正在检查连接状态")
        }
        if showingPlugins && configuration?.allowsStatusCheck == true {
          Button("刷新", systemImage: "arrow.clockwise") {
            operation = Task { await refresh(); operation = nil }
          }
          .disabled(operation != nil || checking || configuration?.apps.isEmpty != false)
        }
      }
      Text("连接配置保存在这台 Mac 的 Pi 配置中，新建任务时可由 Pi Bot 使用。")
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.textSecondary)
    }
  }

  private func filterPill(_ title: String, for option: PiConnector.Category?) -> some View {
    Button { category = option } label: {
      Text(title).font(Theme.Typography.metaMedium)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(category == option ? Theme.Palette.surfaceRaised : Theme.Palette.surface, in: Capsule())
    }
    .buttonStyle(PressableButtonStyle())
    .accessibilityAddTraits(category == option ? .isSelected : [])
  }

  private func connectorRow(_ app: PiConnector) -> some View {
    let saved = configuration?.apps.contains(app) == true
    let state = saved ? (states[app.id] ?? .configured) : nil
    return HStack(spacing: 12) {
      FeatureGlyph(symbol: app.symbol, size: 33)
      VStack(alignment: .leading, spacing: 3) {
        Text(app.name).font(Theme.Typography.metaMedium)
        Text(app.detail).font(Theme.Typography.meta).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      if let state {
        Text(statusLabel(state)).font(Theme.Typography.meta)
          .foregroundStyle(state == .connected ? Color.green : .secondary)
      }
      if state != .connected {
        Button(saved ? "重新连接" : "连接") { connect(app) }
          .accessibilityLabel("\(saved ? "重新连接" : "连接") \(app.name)")
          .disabled(operation != nil || checking)
      }
      if saved {
        Menu {
          Button("断开连接…", systemImage: "link.badge.minus") { pendingDisconnect = app }
        } label: {
          Label("管理 \(app.name)", systemImage: "ellipsis")
            .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("管理 \(app.name)")
        .disabled(operation != nil || checking)
      }
    }
    .padding(.vertical, 8)
  }

  private var customForm: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("为 Pi 添加远程 MCP 服务器。若服务需要授权，Iori 会打开服务方的登录页面。")
        .font(Theme.Typography.meta).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text("名称").font(Theme.Typography.metaMedium)
        TextField("名称", text: $name).labelsHidden().accessibilityLabel("连接器名称")
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("MCP 服务器 URL").font(Theme.Typography.metaMedium)
        TextField("https://example.com/mcp", text: $endpoint)
          .labelsHidden().accessibilityLabel("MCP 服务器 URL")
      }
      if let error { errorLine(error) }
      Spacer()
      HStack {
        Spacer()
        Button("取消") { adding = false; error = nil }
        Button("连接") {
          do {
            let app = try PiConnector.custom(name: name, endpoint: endpoint)
            if let saved = configuration?.apps.first(where: { $0.endpoint == app.endpoint })
              ?? PiConnector.catalog.first(where: { $0.endpoint == app.endpoint })
            {
              adding = false
              query = ""
              if states[saved.id] != .connected { connect(saved) }
            } else {
              adding = false
              query = ""
              connect(app)
            }
          } catch {
            self.error = error.localizedDescription
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || endpoint.isEmpty)
      }
    }
  }

  private func errorLine(_ message: String) -> some View {
    Label(message, systemImage: "exclamationmark.circle")
      .font(Theme.Typography.meta)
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

  private func refresh() async {
    guard !checking else { return }
    checking = true
    error = nil
    defer { checking = false }
    do {
      configuration = try client.configuration()
      states = try await client.statuses()
      configuration = try client.configuration()
    } catch is CancellationError {
      // Dismissing the sheet also dismisses a refresh.
    } catch {
      states = [:]
      self.error = error.localizedDescription
    }
  }

  private func connect(_ app: PiConnector) {
    guard operation == nil, !checking else { return }
    error = nil
    connecting = app
    operation = Task {
      defer { connecting = nil; operation = nil }
      do {
        try await client.connect(app)
        configuration = try client.configuration()
        states[app.id] = .connected
        if app.category == .custom { category = nil }
      } catch is CancellationError {
        configuration = try? client.configuration()
        states[app.id] = .configured
      } catch {
        configuration = try? client.configuration()
        states[app.id] = .unavailable
        self.error = error.localizedDescription
      }
    }
  }

  private func disconnect(_ app: PiConnector) {
    guard operation == nil, !checking else { return }
    error = nil
    operation = Task {
      defer { operation = nil }
      do {
        try await client.disconnect(app)
        configuration = try client.configuration()
        states.removeValue(forKey: app.id)
      } catch is CancellationError {
        configuration = try? client.configuration()
        states.removeValue(forKey: app.id)
      } catch {
        configuration = try? client.configuration()
        states.removeValue(forKey: app.id)
        self.error = error.localizedDescription
      }
    }
  }
}

#Preview {
  AppConnectionsSheet()
}
