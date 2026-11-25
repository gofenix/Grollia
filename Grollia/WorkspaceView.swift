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
  /// Pi is the default because it costs about a tenth of what a Claude process
  /// does while keeping the same resident-conversation behaviour: one process,
  /// many turns, steering and images included.
  @State private var newBotRuntime: RuntimeKind = .pi
  @State private var newBotWorkdir = FileManager.default.homeDirectoryForCurrentUser.path
  @State private var newBotShape: AvatarShape = .circle
  @State private var newBotColor: AvatarColor = .moss
  @State private var chosen: Set<UUID> = []
  @State private var editing: Agent?
  /// The roster's visibility, owned here rather than left to SwiftUI.
  ///
  /// The window drops the system's sidebar toggle (see `SidebarToggleRemover`),
  /// so without an explicit binding a collapsed roster would have no way back:
  /// the split view remembers the collapse and nothing on screen reopens it.
  @State private var columnVisibility: NavigationSplitViewVisibility = .all
  @State private var searchOpen = false
  @FocusState private var searching: Bool
  /// The reader's own colour, used for their message bubbles.
  ///
  /// Stored in the app's defaults rather than the model: it is a preference about
  /// this installation, not a fact about any conversation, and every thread reads
  /// the same value.
  @AppStorage("readerColor") private var readerColorName = "graphite"
  @State private var showReaderColor = false

  private var readerColor: AvatarColor? {
    AvatarColor(rawValue: readerColorName)
  }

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
    newBotRuntime = .pi
    newBotWorkdir = FileManager.default.homeDirectoryForCurrentUser.path
    let mark = AvatarStyle.resolve(name: "", shape: "", color: "")
    newBotShape = mark.shape
    newBotColor = mark.color
    showNewBot = true
  }

  private var roster: [RosterEntry] {
    store.roster(threads, bots: agents, query: search, archived: showArchived)
  }

  /// Search stays a button until it is wanted: a permanent field would spend the
  /// roster's top row on a control that is idle almost all the time.
  private var rosterHeader: some View {
    HStack(spacing: 8) {
      if searchOpen {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textTertiary)
          TextField("Search", text: $search)
            .textFieldStyle(.plain).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textPrimary)
            .focused($searching)
            .onSubmit { closeSearch() }
          Button {
            closeSearch()
          } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
              .foregroundStyle(Theme.Palette.textTertiary)
              .frame(width: 16, height: 16)
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityLabel("Close search")
          .help("Close search")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Theme.Palette.surface, in: Capsule())
        .gHairlineBorder(999)
        .transition(.opacity.combined(with: .move(edge: .trailing)))
      } else {
        CircleGlyphButton(symbol: "magnifyingglass", label: "Search") {
          withAnimation(Theme.Motion.ease(Theme.Motion.standard)) { searchOpen = true }
          searching = true
        }
      }
      Spacer(minLength: 0)
      Menu {
        Button("New Bot…") { startNewBot() }.keyboardShortcut("n", modifiers: .command)
        Button("New group room") { showRoom = true }
        Divider()
        Button("Manage Bots") { showAgents = true }
        Button(showArchived ? "Hide archived" : "Show archived") {
          showArchived.toggle()
        }
      } label: {
        CircleGlyphLabel(symbol: "plus")
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel("New Bot")
      .help("New Bot (⌘N)")
    }
    .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
    .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: searchOpen)
  }

  private func closeSearch() {
    search = ""
    searching = false
    withAnimation(Theme.Motion.ease(Theme.Motion.standard)) { searchOpen = false }
  }

  /// The foot of the roster: who is signed in, and the way into the bot list.
  ///
  /// It is the one place in the window that is not a conversation, which is why
  /// it sits apart on its own hairline instead of flowing with the rows.
  private var rosterFooter: some View {
    VStack(spacing: 0) {
      Hairline()
      HStack(spacing: 9) {
        // The reader's own mark, in the colour their messages use. Clicking it
        // is how that colour changes: the choice belongs to the person, not to a
        // bot, so it does not live in the bot editor.
        Button {
          showReaderColor.toggle()
        } label: {
          Image(systemName: "person.fill")
            .font(.system(size: 11))
            .foregroundStyle(
              readerColor == nil ? Theme.Palette.textSecondary : Theme.Palette.readerBubble(readerColor)
            )
            .frame(width: 24, height: 24)
            .background(Theme.Palette.surfaceRaised, in: Circle())
            .overlay(
              Circle().strokeBorder(
                readerColor == nil
                  ? Theme.Palette.hairline
                  : Theme.Palette.readerBubble(readerColor).opacity(0.28),
                lineWidth: 1))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Your colour")
        .help("Your colour")
        .popover(isPresented: $showReaderColor, arrowEdge: .top) {
          readerColorPicker
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(NSFullUserName()).font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Text("Local workspace").font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
        }
        Spacer(minLength: 4)
        Button {
          showAgents = true
        } label: {
          Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Manage Bots")
        .help("Manage Bots")
      }
      .padding(.horizontal, 12).padding(.vertical, 9)
    }
    .background(Theme.Palette.sidebar)
  }

  /// Graphite default plus the twelve muted hues, shown as the bubble they produce:
  /// picking a colour here is picking how your own messages look.
  private var readerColorPicker: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Your colour").font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textPrimary)
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 8), count: 7), spacing: 8) {
        Button {
          readerColorName = "graphite"
        } label: {
          Circle()
            .fill(Theme.Palette.readerBubble(nil))
            .frame(width: 28, height: 28)
            .overlay(
              Circle()
                .strokeBorder(
                  readerColor == nil ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
                .padding(-3)
            )
        }
        .buttonStyle(.plain)
        .help("Graphite (Default)")
        .accessibilityLabel("Graphite")
        ForEach(AvatarColor.allCases, id: \.self) { option in
          Button {
            readerColorName = option.rawValue
          } label: {
            Circle()
              .fill(Theme.Palette.readerBubble(option))
              .frame(width: 28, height: 28)
              .overlay(
                Circle()
                  .strokeBorder(
                    option == readerColor ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
                  .padding(-3)
              )
          }
          .buttonStyle(.plain)
          .help(option.label)
          .accessibilityLabel(option.label)
        }
      }
    }
    .padding(14)
  }

  var body: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      VStack(spacing: 0) {
        rosterHeader
        List(selection: $selection) {
          // Bots and rooms are two kinds of thing, not one list sorted by time:
          // a bot is someone you talk to and a room is something you started.
          // Mixing them meant finding a bot again every time a room spoke.
          // One list, most recent first, exactly like a chat app's history. Bots
          // and rooms are both conversations here; sorting them apart made the
          // roster two lists to scan instead of one.
          ForEach(roster) { entry in
            switch entry {
            case .bot(let bot, let thread):
              BotRow(bot: bot, thread: thread, store: store).tag(thread.id)
                .listRowSeparator(.hidden)
                .rosterRow(selected: selection == thread.id)
                .contextMenu {
                  Button("Edit bot") { editing = bot }
                }
            case .thread(let thread):
              ThreadRow(thread: thread, store: store).tag(thread.id)
                .listRowSeparator(.hidden)
                .rosterRow(selected: selection == thread.id)
                .contextMenu {
                  Button(thread.archived ? "Restore" : "Archive") {
                    store.archive(thread, archived: !thread.archived)
                  }
                }
            }
          }
        }
        .listStyle(.sidebar)
        // The roster is its own quiet plane, not the system's translucent
        // sidebar: on a near-black canvas the material reads as a smudge.
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.sidebar)
        .environment(\.defaultMinListRowHeight, 0)
        .listRowSeparator(.hidden)
        .listRowInsets(
          EdgeInsets(
            top: 2, leading: Theme.Metrics.rosterInset, bottom: 2,
            trailing: Theme.Metrics.rosterInset))
        if roster.isEmpty {
          Text(
            showArchived
              ? "No archived conversations" : "Nothing matches that search."
          )
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).padding()
        }
        Spacer(minLength: 0)
        rosterFooter
      }
      // The window's safe area already keeps the column clear of the traffic
      // lights, so the search row needs no inset of its own.
      .navigationSplitViewColumnWidth(min: 245, ideal: 270, max: 340)
    } detail: {
      // With the system toggle removed, a hidden roster needs its own way back.
      // The control only exists while the column is collapsed, so it never adds
      // chrome to the ordinary window.
      HStack(spacing: 0) {
        if columnVisibility == .detailOnly {
          Button {
            columnVisibility = .all
          } label: {
            Image(systemName: "sidebar.left")
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(width: 34, height: 30)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("Show the roster")
          .padding(.leading, 8)
        }
        if let thread = selectedThread {
          ConversationView(thread: thread, store: store, readerColor: readerColor)
            .id(thread.id)
        } else {
          ContentUnavailableView(
            "Choose a conversation", systemImage: "text.alignleft",
            description: Text("Create a bot from the menu, or open a room."))
        }
      }
    }
    // With the title bar hidden the sidebar toggle floats over the roster as an
    // unlabelled square. SwiftUI will not remove that default item, so drop it
    // through AppKit; the traffic lights stay where they are.
    .modifier(HideSidebarToggleModifier())
    .background(SidebarToggleRemover())
    .sheet(isPresented: $showRoom) {
      VStack(alignment: .leading, spacing: 14) {
        Text("Choose Bots").font(Theme.Typography.h2)
        Text(
          "Codex and Claude members. Every member is asked, in domain order; each decides for itself whether it has anything to add. Mention a member to choose exactly who answers."
        ).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        ForEach(agents.filter { RuntimeCapabilities.isVerified($0.runtime) }) { agent in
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
        Text("Bots").font(Theme.Typography.h1)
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
          Text("Create New Bot").font(Theme.Typography.h2)
          Spacer()
          Button {
            showNewBot = false
          } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
              .frame(width: 22, height: 22)
              .background(Theme.Palette.surface, in: Circle())
              .foregroundStyle(Theme.Palette.textSecondary)
          }
          .buttonStyle(PressableButtonStyle())
          .keyboardShortcut(.cancelAction)
          .accessibilityLabel("Close")
          .help("Close")
        }
        // Name first, then the mark, so the sheet follows the order a person
        // actually decides in.
        TextField("Name your bot", text: $newBotName)
          .textFieldStyle(.plain).font(.system(size: 15))
          .padding(.horizontal, 12).padding(.vertical, 9)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow))
          .gHairlineBorder(Theme.Metrics.radiusRow)
          .onSubmit { createBot() }
        AvatarPicker(shape: $newBotShape, color: $newBotColor)
        HStack(spacing: 8) {
          Text("Runtime").font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(width: 58, alignment: .leading)
          Picker("Runtime", selection: $newBotRuntime) {
            ForEach(RuntimeKind.allCases, id: \.self) { runtime in
              Text(RuntimeCapabilities.isVerified(runtime)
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
    // One accent for the whole window, and it is grey. Colour is left to the bot
    // marks and links, which are the only things that need it.
    .tint(Theme.Palette.accent)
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

/// One conversation in the roster: who, what was said, and when.
///
/// A chat list, not a dashboard: the title and the last line are the whole row,
/// because that is what tells two conversations apart. Anything else — a
/// runtime badge, a count, a second status line — is noise at this size.
private struct BotRow: View {
  let bot: Agent
  let thread: ChatThread?
  let store: SessionStore
  var body: some View {
    RosterRow(
      title: bot.name,
      preview: thread?.preview ?? "Start a conversation",
      activity: thread.flatMap { store.activity(for: $0) },
      hasUnread: thread?.hasUnreadTaskUpdate == true,
      hasFailure: thread?.hasUnreadTaskFailure == true,
      mark: { AvatarView(style: bot.avatarStyle, size: 28) }
    )
  }
}

private struct ThreadRow: View {
  let thread: ChatThread
  let store: SessionStore
  var body: some View {
    RosterRow(
      title: thread.title,
      preview: thread.preview,
      activity: store.activity(for: thread),
      hasUnread: thread.hasUnreadTaskUpdate == true,
      hasFailure: thread.hasUnreadTaskFailure == true,
      mark: {
        if thread.kind == .group {
          RoomMark(members: thread.members, size: 28)
        } else if let agent = thread.agent {
          AvatarView(style: agent.avatarStyle, size: 28)
        } else {
          Image(systemName: "bubble.left.fill").font(.system(size: 11.5))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
            .background(Theme.Palette.surfaceRaised, in: Circle())
            .overlay(Circle().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        }
      }
    )
  }
}

/// One row of the roster: a mark, the name and the last thing said.
///
/// Bots and rooms render through this so they sit in one visual column instead
/// of two dialects of the same row. The row carries no clock: the list is
/// already ordered by recency, and a column of times down the sidebar competes
/// with the names for the eye.
private struct RosterRow<Mark: View>: View {
  let title: String
  let preview: String
  let activity: LiveActivity?
  var hasUnread = false
  var hasFailure = false
  @ViewBuilder let mark: () -> Mark

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      mark()
      // A name and its last line are two thoughts, not one paragraph: the gap
      // between them is what lets the eye stop at the name first.
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(title).font(Theme.Typography.byline)
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Spacer(minLength: 4)
          if hasUnread {
            Circle()
              .fill(hasFailure ? Theme.Palette.danger : Theme.Palette.textPrimary)
              .frame(width: 7, height: 7)
              .accessibilityLabel(hasFailure ? "Background task failed" : "New task result")
          }
        }
        if let activity {
          LiveStatusLine(activity: activity)
        } else {
          Text(preview).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
      }
    }
    // The row fills its cell: the selection cover is painted behind the content,
    // so content that hugs its text would leave the list's own highlight showing
    // in the strip beside it.
    .frame(maxWidth: .infinity, alignment: .leading)
    // The plate behind this row is inset by 6, so the content carries the same
    // inset: without it the avatar would sit on the plate's edge.
    .padding(.horizontal, 6)
    .padding(.vertical, 7)
    .accessibilityElement(children: .combine)
  }
}

private struct HideSidebarToggleModifier: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 15.0, *) {
      content.toolbar(removing: .sidebarToggle)
    } else {
      content
    }
  }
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
  /// The identifier SwiftUI used before macOS 27.
  private static let swiftUIToggle = "com.apple.SwiftUI.navigationSplitView.toggleSidebar"
  private weak var wrapped: NSToolbarDelegate?

  /// Whether an item is the sidebar toggle, whichever name it goes by now.
  ///
  /// macOS 27 reintroduced the item under a new identifier, and an identifier
  /// list is easy to fall behind on. The action is the durable fact: whatever the
  /// item is called, it exists to toggle the split view's sidebar.
  @MainActor static func isSidebarToggle(_ item: NSToolbarItem) -> Bool {
    if isSidebarToggle(item.itemIdentifier) { return true }
    if item.action == #selector(NSSplitViewController.toggleSidebar(_:)) { return true }
    return item.isNavigational
  }

  static func isSidebarToggle(_ identifier: NSToolbarItem.Identifier) -> Bool {
    if identifier == .sidebarTrackingSeparator { return false }
    return identifier == .toggleSidebar
      || identifier.rawValue == swiftUIToggle
      || identifier.rawValue.localizedCaseInsensitiveContains("toggleSidebar")
      || identifier.rawValue.localizedCaseInsensitiveContains("sidebar")
  }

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
    where isSidebarToggle(toolbar.items[index]) {
      toolbar.items[index].isHidden = true
      toolbar.removeItem(at: index)
    }
  }

  private func keep(_ ids: [NSToolbarItem.Identifier]?) -> [NSToolbarItem.Identifier] {
    (ids ?? []).filter { !Self.isSidebarToggle($0) }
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
    if Self.isSidebarToggle(identifier) { return nil }
    return wrapped?.toolbar?(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: flag)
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
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        SidebarToggleFilteringDelegate.removeHiddenItems(from: self.toolbar)
      }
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
              Text(RuntimeCapabilities.isVerified(runtime)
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
      if agent.runtime == .codex || agent.runtime == .pi {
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
