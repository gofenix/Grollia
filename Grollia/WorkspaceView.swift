import GrolliaCore
import SwiftData
import SwiftUI

struct WorkspaceView: View {
  @Query(sort: \ChatThread.updatedAt, order: .reverse) private var threads: [ChatThread]
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var store: SessionStore
  @State private var selection: UUID?
  @State private var search = ""
  @State private var showArchived = false
  @State private var showAgents = false
  @State private var showRoom = false
  @State private var showNewBot = false
  @State private var newBotName = ""
  @State private var newBotRuntime: RuntimeKind = .codex
  @State private var newBotWorkdir = FileManager.default.homeDirectoryForCurrentUser.path
  @State private var newBotShape: AvatarShape = .circle
  @State private var newBotColor: AvatarColor = .moss
  @State private var chosen: Set<UUID> = []
  @State private var editing: Agent?

  init(store: SessionStore) { _store = State(initialValue: store) }

  private var selectedThread: ChatThread? { threads.first { $0.id == selection } }

  private func home(_ bot: Agent) -> ChatThread? {
    bot.botThreadID.flatMap { id in threads.first { $0.id == id } }
  }

  private func createBot() {
    guard let bot = store.createBot(
      name: newBotName, runtime: newBotRuntime, workdir: newBotWorkdir,
      shape: newBotShape, color: newBotColor) else { return }
    showNewBot = false
    if let thread = store.homeThread(for: bot) { selection = thread.id }
  }

  /// Keeps one live conversation per bot even if an older build archived it.
  private func repairBotHomes() {
    for bot in agents where home(bot) == nil { _ = store.homeThread(for: bot) }
  }

  private func startNewBot() {
    newBotName = ""
    newBotRuntime = .codex
    newBotWorkdir = FileManager.default.homeDirectoryForCurrentUser.path
    let mark = AvatarStyle.resolve(name: "", shape: "", color: "")
    newBotShape = mark.shape
    newBotColor = mark.color
    showNewBot = true
  }

  private var roster: [RosterEntry] {
    store.roster(threads, bots: agents, query: search, archived: showArchived)
  }

  var body: some View {
    NavigationSplitView {
      VStack(spacing: 0) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
          TextField("Search", text: $search)
            .textFieldStyle(.plain).font(.system(size: 13))
          Menu {
            Button("New Bot…") { startNewBot() }.keyboardShortcut("n", modifiers: .command)
            Button("New group room") { showRoom = true }
            Divider()
            Button("Manage Bots") { showAgents = true }
            Button(showArchived ? "Hide archived" : "Show archived") {
              showArchived.toggle()
            }
          } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
              .frame(width: 26, height: 26)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden)
          .fixedSize()
          .accessibilityLabel("New Bot")
          .help("New Bot (⌘N)")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)

        List(selection: $selection) {
          ForEach(roster) { entry in
            switch entry {
            case .bot(let bot, let thread):
              // A bot always keeps one live conversation, so it is not archived
              // from the roster; only its settings are editable here.
              BotRow(bot: bot, thread: thread, store: store).tag(thread.id)
                .contextMenu {
                  Button("Edit bot") { editing = bot }
                }
            case .thread(let thread):
              ThreadRow(thread: thread, store: store).tag(thread.id)
                .contextMenu {
                  Button(thread.archived ? "Restore" : "Archive") {
                    store.archive(thread, archived: !thread.archived)
                  }
                }
            }
          }
        }
        .listStyle(.sidebar)
        if roster.isEmpty {
          Text(
            showArchived
              ? "No archived conversations" : "Nothing matches that search."
          )
          .font(.caption).foregroundStyle(.secondary).padding()
        }
      }
      // The window's safe area already keeps the column clear of the traffic
      // lights, so the search row needs no inset of its own.
      .navigationSplitViewColumnWidth(min: 245, ideal: 270, max: 340)
    } detail: {
      if let thread = selectedThread {
        ConversationView(thread: thread, store: store).id(thread.id)
      } else {
        ContentUnavailableView(
          "Choose a conversation", systemImage: "text.alignleft",
          description: Text("Create a bot from the menu, or open a room."))
      }
    }
    // With the title bar hidden the sidebar toggle floats over the roster as an
    // unlabelled square. SwiftUI will not remove that default item, so drop it
    // through AppKit; the traffic lights stay where they are.
    .background(SidebarToggleRemover())
    .sheet(isPresented: $showRoom) {
      VStack(alignment: .leading, spacing: 14) {
        Text("Choose Bots").font(.headline)
        Text(
          "Codex members only. One responder by default. Explicit mentions select up to two identities. Domain keywords filter candidates; each local agent judges whether to contribute."
        ).font(.caption)
        ForEach(agents.filter { $0.runtime == .codex }) { agent in
          Toggle(
            agent.name + " · " + agent.domain,
            isOn: Binding(
              get: { chosen.contains(agent.id) },
              set: { value in
                if value { chosen.insert(agent.id) } else { chosen.remove(agent.id) }
              }))
        }
        HStack {
          Button("Cancel") { showRoom = false }
          Button("Create room") {
            if let room = store.createRoom(
              title: "New room", agents: agents.filter { chosen.contains($0.id) })
            {
              selection = room.id
              chosen = []
              showRoom = false
            }
          }.disabled(chosen.count < 2)
        }
      }.padding(24).frame(width: 460)
    }
    .sheet(isPresented: $showAgents) {
      VStack(alignment: .leading) {
        Text("Bots").font(.title2)
        ScrollView {
          ForEach(agents) { agent in
            AgentEditor(agent: agent, store: store).padding(.vertical, 8).disabled(
              !store.active.isEmpty || !store.groupTasks.isEmpty)
          }
        }
        HStack {
          Button("New Bot…") { showAgents = false; startNewBot() }
          Button("Done") {
            store.save()
            showAgents = false
          }
        }
      }.padding(24).frame(width: 540, height: 580)
    }
    .sheet(isPresented: $showNewBot) {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Text("Create New Bot").font(.title3.weight(.semibold))
          Spacer()
          Button {
            showNewBot = false
          } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
              .frame(width: 22, height: 22)
              .background(Color.primary.opacity(0.06), in: Circle())
          }
          .buttonStyle(.plain)
          .keyboardShortcut(.cancelAction)
          .accessibilityLabel("Close")
          .help("Close")
        }
        // Name first, then the mark, so the sheet follows the order a person
        // actually decides in.
        TextField("Name your bot", text: $newBotName)
          .textFieldStyle(.plain).font(.system(size: 15))
          .padding(.horizontal, 12).padding(.vertical, 9)
          .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
          .overlay(
            RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1)
          )
          .onSubmit { createBot() }
        AvatarPicker(shape: $newBotShape, color: $newBotColor)
        HStack(spacing: 8) {
          Text("Runtime").font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(width: 58, alignment: .leading)
          Picker("Runtime", selection: $newBotRuntime) {
            ForEach(RuntimeKind.allCases, id: \.self) { runtime in
              Text(runtime == .codex || runtime == .claude
                ? runtime.rawValue.capitalized
                : runtime.rawValue + " · Unverified").tag(runtime)
            }
          }
          .labelsHidden()
        }
        TextField("Working directory", text: $newBotWorkdir)
          .textFieldStyle(.roundedBorder).font(.system(size: 12))
        Text(
          "A bot keeps one conversation that grows over time. Grollia drives the local CLI you already use, and tools run without an approval prompt. Codex and Claude are verified."
        )
        .font(.caption).foregroundStyle(.secondary)
        HStack {
          Button("Cancel") { showNewBot = false }.keyboardShortcut(.cancelAction)
          Spacer()
          Button("Create") { createBot() }
            .keyboardShortcut(.defaultAction)
            .disabled(newBotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }.padding(24).frame(width: 500)
    }
    .sheet(item: $editing) { bot in
      VStack(alignment: .leading, spacing: 14) {
        Text("Edit bot").font(.title2)
        AgentEditor(agent: bot, store: store)
        HStack {
          Spacer()
          Button("Done") {
            _ = store.save()
            editing = nil
          }
        }
      }.padding(24).frame(width: 520)
    }
    .tint(.grolliaGreen)
    .frame(minWidth: 820, minHeight: 620)
    .onAppear {
      repairBotHomes()
      if selection == nil { selection = roster.first?.id }
    }
    .alert(
      "Local storage",
      isPresented: Binding(
        get: { store.errorMessage != nil },
        set: { if !$0 { store.errorMessage = nil } })
    ) {
      Button("OK") { store.errorMessage = nil }
    } message: {
      Text(store.errorMessage ?? "")
    }
  }
}

private struct BotRow: View {
  let bot: Agent
  let thread: ChatThread?
  let store: SessionStore
  private var verified: Bool { bot.runtime == .codex || bot.runtime == .claude }
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      AvatarView(style: bot.avatarStyle, size: 26)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 1) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(bot.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
          Spacer(minLength: 4)
          if let thread {
            Text(thread.updatedAt, style: .time).font(.system(size: 10))
              .foregroundStyle(.tertiary)
          }
        }
        if let activity = thread.flatMap({ store.activity(for: $0) }) {
          LiveStatusLine(activity: activity)
        } else {
          Text(thread?.preview ?? "Start a conversation")
            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
        }
        // The header already carries the verified badge; only warn here.
        if !verified {
          Text("\(bot.runtime.rawValue.capitalized) · Unverified")
            .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
        }
      }
    }
    .padding(.vertical, 5)
    .accessibilityElement(children: .combine)
  }
}

private struct ThreadRow: View {
  let thread: ChatThread
  let store: SessionStore
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      // A room has no avatar of its own, so it gets the same footprint as a bot
      // avatar rather than a bare glyph, keeping one column of marks in the list.
      Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 12))
        .foregroundStyle(Color.grolliaGreen)
        .frame(width: 26, height: 26)
        .background(Color.grolliaGreen.opacity(0.14), in: Circle())
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 1) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(thread.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
          Spacer(minLength: 4)
          Text(thread.updatedAt, style: .time).font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        if let activity = store.activity(for: thread) {
          LiveStatusLine(activity: activity, showSender: thread.kind == .group)
        } else {
          Text(thread.preview).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
        }
        Text(
          thread.kind == .group
            ? thread.members.sorted { $0.position < $1.position }.compactMap { $0.agent?.name }
              .joined(separator: " · ")
            : thread.agent?.name ?? "Assistant"
        ).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
      }
    }
    .padding(.vertical, 5)
    .accessibilityElement(children: .combine)
  }
}

extension Color {
  static let grolliaGreen = Color(red: 0.23, green: 0.43, blue: 0.32)
}

/// Drops the automatic sidebar toggle from the window toolbar.
///
/// SwiftUI keeps injecting that item for a `NavigationSplitView`, and
/// `.toolbar(removing: .sidebarToggle)` does not reach it once the title bar is
/// hidden. Hiding the whole toolbar is worse: it also hides the traffic lights.
/// Removing the item directly does not stick either, because the toolbar asks
/// its delegate for the default identifiers again on the next validation pass.
/// So this wraps the delegate and filters that one identifier out.
private struct SidebarToggleRemover: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView {
    // `layout()` re-installs the filter, so it survives the toolbar being rebuilt
    // when a sheet opens or the split view reconfigures.
    SidebarToggleHostingView(frame: .zero)
  }

  func updateNSView(_ view: NSView, context: Context) {
    DispatchQueue.main.async { SidebarToggleFilteringDelegate.install(on: view.window) }
  }
}

private final class SidebarToggleHostingView: NSView {
  override func layout() {
    super.layout()
    SidebarToggleFilteringDelegate.install(on: window)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    SidebarToggleFilteringDelegate.install(on: window)
  }
}

private final class SidebarToggleFilteringDelegate: NSObject, NSToolbarDelegate {
  private static let hidden = "com.apple.SwiftUI.navigationSplitView.toggleSidebar"
  private weak var wrapped: NSToolbarDelegate?

  init?(wrapping delegate: NSToolbarDelegate?) {
    guard let delegate, !(delegate is SidebarToggleFilteringDelegate) else { return nil }
    wrapped = delegate
  }

  @MainActor static func install(on window: NSWindow?) {
    guard let toolbar = window?.toolbar else { return }
    if !(toolbar.delegate is SidebarToggleFilteringDelegate) {
      guard let proxy = SidebarToggleFilteringDelegate(wrapping: toolbar.delegate) else { return }
      objc_setAssociatedObject(
        toolbar, Unmanaged.passUnretained(toolbar).toOpaque(), proxy, .OBJC_ASSOCIATION_RETAIN)
      toolbar.delegate = proxy
    }
    removeHiddenItems(from: toolbar)
    // Hiding the identifiers is not enough on its own: SwiftUI rebuilds the
    // toolbar on some layout changes and puts its toggle back, so watch for the
    // item returning instead of relying on the next layout pass.
    SidebarToggleItemWatcher.install(on: toolbar)
  }

  @MainActor static func removeHiddenItems(from toolbar: NSToolbar) {
    for index in toolbar.items.indices.reversed()
    where toolbar.items[index].itemIdentifier.rawValue == hidden {
      toolbar.removeItem(at: index)
    }
  }

  private func keep(_ ids: [NSToolbarItem.Identifier]?) -> [NSToolbarItem.Identifier] {
    (ids ?? []).filter { $0.rawValue != Self.hidden }
  }

  @MainActor func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    keep(wrapped?.toolbarDefaultItemIdentifiers?(toolbar))
  }

  @MainActor func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    keep(wrapped?.toolbarAllowedItemIdentifiers?(toolbar))
  }

  @MainActor func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    wrapped?.toolbar?(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: flag)
  }

  override func responds(to selector: Selector!) -> Bool {
    super.responds(to: selector) || (wrapped?.responds(to: selector) ?? false)
  }

  override func forwardingTarget(for selector: Selector!) -> Any? {
    wrapped?.responds(to: selector) == true ? wrapped : super.forwardingTarget(for: selector)
  }
}

/// Removes SwiftUI's sidebar toggle again whenever the toolbar re-adds it.
@MainActor private final class SidebarToggleItemWatcher: NSObject {
  private let toolbar: NSToolbar

  static func install(on toolbar: NSToolbar) {
    guard objc_getAssociatedObject(toolbar, &watcherKey) == nil else { return }
    guard let watcher = SidebarToggleItemWatcher(toolbar: toolbar) else { return }
    objc_setAssociatedObject(toolbar, &watcherKey, watcher, .OBJC_ASSOCIATION_RETAIN)
  }

  private init?(toolbar: NSToolbar) {
    self.toolbar = toolbar
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(itemWillBeAdded(_:)), name: NSToolbar.willAddItemNotification,
      object: toolbar)
  }

  @objc private func itemWillBeAdded(_ notification: Notification) {
    MainActor.assumeIsolated {
      SidebarToggleFilteringDelegate.removeHiddenItems(from: toolbar)
    }
  }
}

private nonisolated(unsafe) var watcherKey: UInt8 = 0

struct AgentEditor: View {
  @Bindable var agent: Agent
  let store: SessionStore
  private var style: Binding<AvatarStyle> {
    Binding(
      get: { agent.avatarStyle },
      set: { newValue in
        agent.avatarShape = newValue.shape.rawValue
        agent.avatarColor = newValue.color.rawValue
        _ = store.save()
      })
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 16) {
        AvatarView(style: agent.avatarStyle, size: 44)
        VStack(alignment: .leading, spacing: 8) {
          TextField("Name", text: $agent.name)
          Picker("Runtime", selection: $agent.runtime) {
            ForEach(RuntimeKind.allCases, id: \.self) { runtime in
              Text(runtime == .codex || runtime == .claude
                ? runtime.rawValue.capitalized
                : runtime.rawValue + " · Unverified").tag(runtime)
            }
          }
        }
      }
      AvatarPicker(
        shape: Binding(get: { style.wrappedValue.shape }, set: { style.wrappedValue.shape = $0 }),
        color: Binding(get: { style.wrappedValue.color }, set: { style.wrappedValue.color = $0 }),
        previewSize: 0
      )
      TextField("Domain keywords (general accepts all)", text: $agent.domain)
      TextField("Instructions", text: $agent.instructions, axis: .vertical).lineLimit(2...6)
      TextField("Default working directory", text: $agent.defaultWorkdir)
      HStack(spacing: 8) {
        Text("Speaks up after").font(.system(size: 12)).foregroundStyle(.secondary)
        Picker("Speaks up after", selection: $agent.proactiveMinutes) {
          Text("Never").tag(0)
          Text("15 min quiet").tag(15)
          Text("1 hour quiet").tag(60)
          Text("1 day quiet").tag(1440)
        }
        .labelsHidden().fixedSize()
        Spacer()
      }
      Text(
        "Off by default. When set, the bot may start its own turn after the conversation has been quiet that long, and it stays silent unless it has something useful to add. An unprompted message is marked in the transcript."
      )
      .font(.caption).foregroundStyle(.secondary)
      RuntimeSettingsView(agent: agent, directory: agent.defaultWorkdir) { store.save() }
      Divider()
    }
  }
}

/// Catalog values are local CLI advertisements, not claims of provider verification.
struct RuntimeSettingsView: View {
  @Bindable var agent: Agent
  var override = ""
  let directory: String
  let save: () -> Bool
  @State private var inspector = RuntimeInspector()
  private var efforts: [String] { inspector.models.first { $0.id == agent.model }?.efforts ?? [] }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(RuntimeCapabilities.verification(agent.runtime)).font(.caption)
      HStack {
        Text(inspector.status).font(.caption).foregroundStyle(.secondary)
        Spacer()
        if inspector.checking {
          Button("Cancel check") { inspector.cancel() }
        } else {
          Button("Refresh availability") {
            inspector.refresh(runtime: agent.runtime, override: override, directory: directory)
          }
        }
      }
      if let binary = inspector.binary {
        Text(binary).font(.caption.monospaced()).textSelection(.enabled)
      }
      Text(RuntimeCapabilities.controlReason(agent.runtime, available: inspector.binary != nil))
        .font(.caption).foregroundStyle(.secondary)
      if agent.runtime == .codex {
        if !inspector.models.isEmpty {
          Picker("Model · advertised, unverified", selection: $agent.model) {
            Text("Runtime default").tag("")
            ForEach(inspector.models) { model in Text(model.name + " · " + model.id).tag(model.id) }
            if !agent.model.isEmpty && !inspector.models.contains(where: { $0.id == agent.model }) {
              Text(agent.model + " · saved value not in catalog, unverified").tag(agent.model)
            }
          }
          Picker("Thinking · advertised, unverified", selection: $agent.effort) {
            Text("Runtime default").tag("")
            ForEach(efforts, id: \.self) { Text($0).tag($0) }
            if !agent.effort.isEmpty && !efforts.contains(agent.effort) {
              Text(agent.effort + " · saved value not advertised, unverified").tag(agent.effort)
            }
          }.disabled(efforts.isEmpty && agent.effort.isEmpty)
        } else {
          Text("Model/thinking choices unavailable until this CLI returns a catalog.")
            .font(.caption).foregroundStyle(.secondary)
        }
        if !agent.model.isEmpty || !agent.effort.isEmpty {
          Text("Saved: \(agent.model.isEmpty ? "runtime model" : agent.model) / \(agent.effort.isEmpty ? "runtime effort" : agent.effort) · custom overrides not live verified")
            .font(.caption).foregroundStyle(.secondary)
          Button("Use runtime defaults") { agent.model = ""; agent.effort = ""; _ = save() }
        }
      } else if agent.runtime == .claude {
        if inspector.claude?.supportsAppendSystemPrompt == true {
          Text("Saved instructions append to Claude's default system prompt on each turn, including resume. Changing instructions starts a fresh CLI session with local conversation context.")
            .font(.caption).foregroundStyle(.secondary)
        } else {
          Text("Instruction support not confirmed. Refresh to check --append-system-prompt. Nonempty instructions block sending if the selected CLI does not advertise support.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Picker("Claude model · advertised, unverified", selection: $agent.model) {
          Text("Runtime default").tag("")
          ForEach(inspector.claude?.models ?? [], id: \.self) { Text($0).tag($0) }
          if !agent.model.isEmpty && !(inspector.claude?.models.contains(agent.model) ?? false) {
            Text(agent.model + " · saved, not advertised").tag(agent.model).disabled(true)
          }
        }
        Picker("Claude effort · advertised, unverified", selection: $agent.effort) {
          Text("Runtime default").tag("")
          ForEach(inspector.claude?.efforts ?? [], id: \.self) { Text($0).tag($0) }
          if !agent.effort.isEmpty && !(inspector.claude?.efforts.contains(agent.effort) ?? false) {
            Text(agent.effort + " · saved, not advertised").tag(agent.effort).disabled(true)
          }
        }
        Text("Runtime default sends no flag. Saved unadvertised values must be reset before sending. CLI help does not guarantee account access or support for every model/effort combination.")
          .font(.caption).foregroundStyle(.secondary)
        if !agent.model.isEmpty || !agent.effort.isEmpty {
          Button("Use runtime defaults") { agent.model = ""; agent.effort = ""; _ = save() }
        }
      }
    }
    .onChange(of: agent.model) { _, _ in
      if agent.runtime == .codex && !efforts.contains(agent.effort) { agent.effort = "" }
      _ = save()
    }
    .onChange(of: agent.effort) { _, _ in _ = save() }
    .onChange(of: agent.runtime) { _, _ in inspector.reset() }
    .onChange(of: override) { _, _ in inspector.reset() }
    .onChange(of: directory) { _, _ in inspector.reset() }
    .onDisappear { inspector.cancel() }
  }
}
