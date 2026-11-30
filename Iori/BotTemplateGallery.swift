import AppKit
import IoriCore
import SwiftUI

/// The template sheet: choose a starting point on the left, read it on the right.
/// Choosing only prefills the new-bot sheet; nothing is created here.
struct BotTemplateGallery: View {
  @Environment(\.dismiss) private var dismiss
  let onUse: (BotTemplate) -> Void

  @State private var query = ""
  @State private var category: BotTemplate.Category?
  @State private var selectedID = BotTemplates.blankID
  @State private var narrowShowsDetail = false
  @FocusState private var searchFocused: Bool

  private var matches: [BotTemplate] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = BotTemplates.all.filter { template in
      if let category, template.category != category { return false }
      guard !needle.isEmpty else { return true }
      return template.name.localizedStandardContains(needle)
        || template.line.localizedStandardContains(needle)
        || template.domain.localizedStandardContains(needle)
        || template.soul.localizedStandardContains(needle)
    }
    // The blank entry is the one fixed first item: no template's ordering can
    // move it, and it never hides behind a category.
    guard let blank = filtered.first(where: { $0.id == BotTemplates.blankID }) else {
      return filtered
    }
    return [blank] + filtered.filter { $0.id != BotTemplates.blankID }
  }

  private var selected: BotTemplate {
    BotTemplates.template(id: selectedID) ?? BotTemplates.all[0]
  }

  private var grouped: [(category: BotTemplate.Category, templates: [BotTemplate])] {
    BotTemplate.Category.allCases.compactMap { category in
      let templates = matches.filter {
        $0.id != BotTemplates.blankID && $0.category == category
      }
      return templates.isEmpty ? nil : (category, templates)
    }
  }

  var body: some View {
    GeometryReader { proxy in
      if proxy.size.width < 700 {
        if narrowShowsDetail {
          VStack(spacing: 0) {
            Button("‹ 所有模板") { narrowShowsDetail = false }
              .font(Theme.Typography.metaMedium)
              .buttonStyle(.plain)
              .foregroundStyle(Theme.Palette.textSecondary)
              .padding(.horizontal, 16)
              .padding(.vertical, 8)
            Hairline()
            detail
          }
        } else {
          list(narrow: true)
        }
      } else {
        HStack(spacing: 0) {
          list(narrow: false).frame(width: 320)
          Rectangle().fill(Theme.Palette.hairline).frame(width: 1)
          detail
        }
      }
    }
    .frame(width: 880, height: 600)
    .background(Theme.Palette.sidebar)
    .onChange(of: matches.map(\.id)) { _, ids in
      // A filter that hides the selected row moves the selection to what is
      // still on screen, so Enter never uses an invisible template.
      if !ids.contains(selectedID) { selectedID = ids.first ?? BotTemplates.blankID }
    }
    .task {
      // The field is created with the sheet; one turn of the run loop is what
      // makes the focus request stick.
      try? await Task.sleep(for: .milliseconds(50))
      searchFocused = true
    }
    .background(
      GalleryKeyCatcher(
        onMove: move,
        onUse: { onUse(selected) },
        onEscape: {
          if !query.isEmpty { query = "" } else { dismiss() }
        }
      ).frame(width: 0, height: 0).accessibilityHidden(true)
    )
  }

  // MARK: - List

  private func list(narrow: Bool) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Text("选择模板").font(Theme.Typography.h2)
          .foregroundStyle(Theme.Palette.textPrimary)
        Spacer(minLength: 8)
        Button { dismiss() } label: {
          Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
            .frame(width: 22, height: 22)
            .background(Theme.Palette.surface, in: Circle())
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("关闭")
        .help("关闭")
      }
      searchField
      chips
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          if matches.contains(where: { $0.id == BotTemplates.blankID }) {
            row(BotTemplates.all[0], narrow: narrow)
          }
          ForEach(grouped, id: \.category) { group in
            Text(group.category.label)
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
              .padding(.horizontal, 14)
              .padding(.top, 10)
              .padding(.bottom, 2)
            ForEach(group.templates) { template in
              row(template, narrow: narrow)
            }
          }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 14)
    .padding(.bottom, 8)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var searchField: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textTertiary)
      TextField("搜索模板", text: $query)
        .textFieldStyle(.plain).font(Theme.Typography.meta)
        .focused($searchFocused)
        .onSubmit { onUse(selected) }
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill").font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textTertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("清除搜索")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 32)
    .background(Theme.Palette.surfaceRaised, in: Capsule())
    .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
  }

  private var chips: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        chip("全部", isOn: category == nil) { category = nil }
        ForEach(BotTemplate.Category.allCases, id: \.self) { option in
          chip(option.label, isOn: category == option) { category = option }
        }
      }
    }
  }

  private func chip(_ label: String, isOn: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(label).font(Theme.Typography.meta)
        .foregroundStyle(isOn ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
          isOn ? Theme.Palette.surfaceRaised : .clear, in: Capsule()
        )
        .overlay(
          Capsule().strokeBorder(
            isOn ? Theme.Palette.hairlineStrong : Theme.Palette.hairline, lineWidth: 1)
        )
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }

  private func row(_ template: BotTemplate, narrow: Bool) -> some View {
    Button {
      selectedID = template.id
      narrowShowsDetail = narrow
    } label: {
      RosterRow(title: template.name, preview: template.line, activity: nil) {
        AvatarView(style: template.mark, size: 30)
      }
      .background(
        selectedID == template.id ? Theme.Palette.selection : .clear,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selectedID == template.id ? .isSelected : [])
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: selectedID)
  }

  private var detail: some View {
    BotTemplateDetail(template: selected) {
      onUse(selected)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  /// Up and down walk the same order the list shows, wrapping at both ends.
  private func move(_ delta: Int) {
    let ids = [BotTemplates.blankID] + grouped.flatMap { $0.templates.map(\.id) }
    guard let index = ids.firstIndex(of: selectedID) else {
      selectedID = ids.first ?? BotTemplates.blankID
      return
    }
    let next = (index + delta + ids.count) % ids.count
    selectedID = ids[next]
  }
}

/// The gallery owns the keyboard while it is open: arrows move, Enter uses the
/// selection, and Escape clears the search before it closes the sheet.
private struct GalleryKeyCatcher: NSViewRepresentable {
  let onMove: (Int) -> Void
  let onUse: () -> Void
  let onEscape: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    context.coordinator.host = view
    context.coordinator.onMove = onMove
    context.coordinator.onUse = onUse
    context.coordinator.onEscape = onEscape
    context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak coordinator = context.coordinator] event in
      MainActor.assumeIsolated { coordinator?.handle(event) == true } ? nil : event
    }
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {
    context.coordinator.onMove = onMove
    context.coordinator.onUse = onUse
    context.coordinator.onEscape = onEscape
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
    if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    coordinator.monitor = nil
  }

  @MainActor final class Coordinator {
    weak var host: NSView?
    var monitor: Any?
    var onMove: (Int) -> Void = { _ in }
    var onUse: () -> Void = {}
    var onEscape: () -> Void = {}

    func handle(_ event: NSEvent) -> Bool {
      guard let window = host?.window, event.window === window,
        event.modifierFlags.intersection([.command, .control, .option]).isEmpty
      else { return false }
      switch event.keyCode {
      case 126: onMove(-1); return true
      case 125: onMove(1); return true
      case 36, 76: onUse(); return true
      case 53: onEscape(); return true
      default: return false
      }
    }
  }
}
