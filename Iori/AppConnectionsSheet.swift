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
    .confirmationDialog("Disconnect \(pendingDisconnect?.name ?? "this app")?",
      isPresented: Binding(get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }),
      presenting: pendingDisconnect
    ) { app in
      Button("Disconnect", role: .destructive) { disconnect(app) }
    } message: { _ in
      Text("Removes this connection and clears its saved Pi sign-in on this Mac. Work already in progress can finish.")
    }
  }

  private var connectionScope: String {
    if let currentRuntime, currentRuntime != .pi {
      return "这些连接器是本机 Pi 的共用配置，当前 Harness 不使用它们。"
    }
    return "这些连接器由此 Mac 上的 Pi Bot 共用，可在 Pi 后台任务中使用。"
  }

  private var header: some View {
    HStack(spacing: 10) {
      if showingPlugins || adding {
        Button("Back", systemImage: "chevron.left") {
          error = nil
          if adding { adding = false } else { showingPlugins = false; query = "" }
        }
        .labelStyle(.iconOnly)
        .help("Back")
        .disabled(operation != nil)
      }
      Text(adding ? "Add a custom connector" : showingPlugins ? "Your plugins" : "Connect apps")
        .font(Theme.Typography.h1)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if !showingPlugins && !adding {
        Button("Your plugins", systemImage: "square.stack") {
          showingPlugins = true
          query = ""
        }
      }
      Button("Close", systemImage: "xmark") { dismiss() }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .keyboardShortcut(.cancelAction)
        .help("Close")
    }
  }

  private var browser: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(showingPlugins ? "Search your plugins" : "Search apps", text: $query)
          .textFieldStyle(.plain)
          .accessibilityIdentifier("connector.search")
        if !query.isEmpty {
          Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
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
          filterPill("All", for: nil)
          filterPill("Productivity", for: .productivity)
          filterPill("Developer tools", for: .developerTools)
          if configuration?.apps.contains(where: { $0.category == .custom }) == true {
            filterPill("Custom", for: .custom)
          }
        }
      }

      if let connecting {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Connecting to \(connecting.name)… Complete sign-in in your browser if prompted.")
            .font(Theme.Typography.meta)
          Spacer()
          Button("Cancel connection") { operation?.cancel() }
        }
      }
      if let error { errorLine(error) }

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          if filtered.isEmpty {
            Text(query.isEmpty ? "No plugins yet. Pick an app or add a custom connector." : "No apps match your search.")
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
        Button("Add a custom connector", systemImage: "plus") {
          name = ""; endpoint = ""; error = nil; adding = true
        }
        .disabled(operation != nil || checking)
        Spacer()
        if showingPlugins && checking {
          ProgressView().controlSize(.small).accessibilityLabel("Checking connections")
        }
        if showingPlugins && configuration?.allowsStatusCheck == true {
          Button("Refresh", systemImage: "arrow.clockwise") {
            operation = Task { await refresh(); operation = nil }
          }
          .disabled(operation != nil || checking || configuration?.apps.isEmpty != false)
        }
      }
      Text("Connections are saved in this Mac’s Pi configuration. Pi bots can use them on new tasks.")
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
        Button(saved ? "Reconnect" : "Connect") { connect(app) }
          .accessibilityLabel("\(saved ? "Reconnect" : "Connect") \(app.name)")
          .disabled(operation != nil || checking)
      }
      if saved {
        Menu {
          Button("Disconnect…", systemImage: "link.badge.minus") { pendingDisconnect = app }
        } label: {
          Label("Manage \(app.name)", systemImage: "ellipsis")
            .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Manage \(app.name)")
        .disabled(operation != nil || checking)
      }
    }
    .padding(.vertical, 8)
  }

  private var customForm: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Add a remote MCP server to Pi. If it needs authorization, Iori opens the provider’s sign-in page.")
        .font(Theme.Typography.meta).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text("Name").font(Theme.Typography.metaMedium)
        TextField("Name", text: $name).labelsHidden().accessibilityLabel("Connector name")
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("MCP server URL").font(Theme.Typography.metaMedium)
        TextField("https://example.com/mcp", text: $endpoint)
          .labelsHidden().accessibilityLabel("MCP server URL")
      }
      if let error { errorLine(error) }
      Spacer()
      HStack {
        Spacer()
        Button("Cancel") { adding = false; error = nil }
        Button("Connect") {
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
    case .configured: "Configured"
    case .connected: "Connected"
    case .needsSignIn: "Sign-in needed"
    case .unavailable: "Unavailable"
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
