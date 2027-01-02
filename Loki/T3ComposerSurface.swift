import AppKit
import LokiCore
import SwiftUI

struct T3QueuedMessageItem: Identifiable, Equatable {
  var id: UUID
  var text: String
  var imagePaths: [URL]
  var attachmentNames: [String]
  var canPromote: Bool
  var canEdit: Bool
  let canSteerNow: Bool
  let promoteHint: String

  init(
    id: UUID, text: String, imagePaths: [URL], attachmentNames: [String],
    canPromote: Bool, canEdit: Bool, canSteerNow: Bool = false,
    promoteHint: String = "移到队首，待当前回复完成后发送"
  ) {
    self.id = id
    self.text = text
    self.imagePaths = imagePaths
    self.attachmentNames = attachmentNames
    self.canPromote = canPromote
    self.canEdit = canEdit
    self.canSteerNow = canSteerNow
    self.promoteHint = promoteHint
  }
}

struct T3TriggerOption: Identifiable, Equatable {
  enum Kind: Equatable {
    case file, folder, bot, group, skill, command
  }

  var id: String
  var kind: Kind
  var title: String
  var subtitle: String
  var badge: String?
  var symbol: String
  var avatarStyle: AvatarStyle?
  var groupMembers: [WorkspaceMember]?
  var payload: String
  var section: String? = nil
}

struct T3ComposerFooterContext: Equatable {
  var workdirPath: String
  var workdirLabel: String
  var branchName: String?
  var localBranches: [String]
  var isGitRepo: Bool
}

struct T3ComposerPendingItem: Identifiable, Equatable {
  var id: UUID
  var filename: String
  var isImage: Bool
  var fileURL: URL?
  var stagedData: Data?
}

struct T3ComposerReplyQuote: Equatable {
  var sender: String
  var text: String
}

struct T3QueuedMessagesDock: View, Equatable {
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.items == rhs.items && lhs.editingID == rhs.editingID && lhs.allowsPromote == rhs.allowsPromote
  }

  var items: [T3QueuedMessageItem]
  var editingID: UUID? = nil
  var allowsPromote: Bool = true
  var onPromote: (UUID) -> Void
  var onMove: (UUID, Int) -> Void
  var onEdit: (UUID) -> Void
  var onDelete: (UUID) -> Void
  var onCancelEdit: () -> Void
  @State private var expanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var foldable: Bool { items.count > 3 && editingID == nil }
  private var visible: [T3QueuedMessageItem] {
    if foldable, !expanded { return Array(items.prefix(2)) }
    return items
  }

  var body: some View {
    if !items.isEmpty {
      VStack(alignment: .trailing, spacing: 8) {
        ForEach(Array(visible.enumerated()), id: \.element.id) { _, item in
          queuedCard(item, index: items.firstIndex(where: { $0.id == item.id }) ?? 0)
        }
        if foldable {
          Button(expanded ? "收起" : "展开其余 \(items.count - 2) 条") {
            expanded.toggle()
          }
          .buttonStyle(QuietHoverStyle(radius: 7))
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 8).padding(.vertical, 4)
        }
      }
      .frame(maxWidth: Theme.Metrics.readingWidth, alignment: .trailing)
      .frame(maxWidth: .infinity, alignment: .trailing)
      .gAnimation(Theme.Motion.snappy, value: items.map(\.id))
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: expanded)
      .onChange(of: items.count) { _, count in
        if count <= 3 { expanded = false }
      }
    }
  }

  private func queuedCard(_ item: T3QueuedMessageItem, index: Int) -> some View {
    let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
    let editing = editingID == item.id
    return VStack(alignment: .trailing, spacing: 4) {
      VStack(alignment: .leading, spacing: 6) {
        if !item.imagePaths.isEmpty {
          HStack(spacing: 6) {
            ForEach(item.imagePaths, id: \.self) { url in
              AttachmentThumbnail(id: Self.stableID(for: url), source: .file(url), size: 36, radius: 8) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(Theme.Palette.surfaceRaised)
                  .frame(width: 36, height: 36)
              }
            }
          }
        }
        if !item.text.isEmpty {
          Text(item.text)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(4)
            .multilineTextAlignment(.leading)
        }
        if !item.attachmentNames.isEmpty {
          Text(item.attachmentNames.joined(separator: " · "))
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary)
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 9)
      .frame(maxWidth: 460, alignment: .leading)
      .background(Theme.Palette.surface.opacity(0.75), in: shape)
      .overlay {
        shape.strokeBorder(
          editing ? Theme.Palette.textPrimary.opacity(0.45) : Theme.Palette.hairlineStrong,
          style: StrokeStyle(lineWidth: 1, dash: [4, 3])
        )
        .allowsHitTesting(false)
      }
      .opacity(editing ? 0.85 : 1)
      actionBar(item, index: index, editing: editing)
        .frame(height: 24)
    }
    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .bottom)))
  }

  @ViewBuilder
  private func actionBar(_ item: T3QueuedMessageItem, index: Int, editing: Bool) -> some View {
    if editing {
      HStack(spacing: 8) {
        Text("正在输入框编辑")
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
        Button("取消", action: onCancelEdit)
          .buttonStyle(QuietHoverStyle(radius: 7))
          .font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 6).padding(.vertical, 3)
      }
    } else {
      HStack(spacing: 4) {
        if allowsPromote {
          Button {
            onPromote(item.id)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: item.canSteerNow ? "arrow.turn.down.right" : "arrow.up.to.line")
              Text(item.canSteerNow ? "立即补充" : "置顶排队")
            }
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(item.canPromote ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
            .padding(.horizontal, 8).padding(.vertical, 4)
          }
          .buttonStyle(QuietHoverStyle(radius: 7))
          .disabled(!item.canPromote)
          .help(item.promoteHint)
        }

        if items.count > 1 {
          iconButton("arrow.up", help: "上移") { onMove(item.id, -1) }
            .disabled(index == 0)
          iconButton("arrow.down", help: "下移") { onMove(item.id, 1) }
            .disabled(index == items.count - 1)
        }

        iconButton("pencil", help: "编辑") { onEdit(item.id) }
          .disabled(!item.canEdit)
        iconButton("xmark", help: "删除") { onDelete(item.id) }
      }
    }
  }

  private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(width: 24, height: 24)
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
    .buttonStyle(QuietHoverStyle(radius: 6))
    .help(help)
    .accessibilityLabel(help)
  }

  private static func stableID(for url: URL) -> UUID {
    var bytes = [UInt8](repeating: 0, count: 16)
    for (index, byte) in url.path.utf8.enumerated() {
      bytes[index % 16] ^= byte &+ UInt8(truncatingIfNeeded: index)
    }
    bytes[6] = (bytes[6] & 0x0F) | 0x40
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3],
      bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11],
      bytes[12], bytes[13], bytes[14], bytes[15]
    ))
  }
}

struct T3ComposerTriggerPopover: View {
  var header: String
  var options: [T3TriggerOption]
  var selectedIndex: Int
  var isLoading: Bool = false
  var emptyMessage: String = "没有匹配项"
  var agents: [WorkspaceAgent] = []
  var onHover: (Int) -> Void
  var onPick: (T3TriggerOption) -> Void

  private var rowHeight: CGFloat { 36 }
  private var sectionHeight: CGFloat { 22 }
  private var headerHeight: CGFloat { 28 }
  private var maxPopoverHeight: CGFloat { 268 }

  private func sectionTitle(at index: Int) -> String? {
    let title = options[index].section
    return index == 0 || options[index - 1].section != title ? title : nil
  }

  private var scrollHeight: CGFloat {
    let sections = options.indices.count { sectionTitle(at: $0) != nil }
    let content = CGFloat(options.count) * rowHeight + CGFloat(sections) * sectionHeight + 4
    return min(maxPopoverHeight - headerHeight, content)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(header)
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.textTertiary)
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
        .frame(height: headerHeight)
        .accessibilityAddTraits(.isHeader)

      if isLoading {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("正在查找…")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 12)
      } else if options.isEmpty {
        Text(emptyMessage)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textTertiary)
          .padding(.horizontal, 10).padding(.vertical, 12)
      } else {
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
              ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                if let title = sectionTitle(at: index) {
                  Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                    .frame(height: sectionHeight)
                    .accessibilityAddTraits(.isHeader)
                }
                row(option, index: index)
                  .id(option.id)
              }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
          }
          .frame(height: scrollHeight)
          .onChange(of: selectedIndex) { _, index in
            guard options.indices.contains(index) else { return }
            proxy.scrollTo(options[index].id, anchor: .center)
          }
        }
      }
    }
    .frame(width: 320, alignment: .leading)
    .frame(maxHeight: maxPopoverHeight, alignment: .top)
    .fixedSize(horizontal: false, vertical: true)
    .popoverPlate(radius: 12)
  }

  private func row(_ option: T3TriggerOption, index: Int) -> some View {
    let selected = index == selectedIndex
    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    return Button {
      onPick(option)
    } label: {
      HStack(spacing: 8) {
        leadingMark(option)
        VStack(alignment: .leading, spacing: 1) {
          Text(option.title)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
          if !option.subtitle.isEmpty {
            Text(option.subtitle)
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textTertiary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
        Spacer(minLength: 8)
        if let badge = option.badge, !badge.isEmpty {
          Text(badge)
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Theme.Palette.surface, in: Capsule())
        }
      }
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
      .background(selected ? Theme.Palette.menuSelection : Color.clear, in: shape)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { if $0 { onHover(index) } }
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: selected)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityLabel(option.badge.map { "\(option.title)，\($0)" } ?? option.title)
  }

  @ViewBuilder
  private func leadingMark(_ option: T3TriggerOption) -> some View {
    if option.kind == .group, let members = option.groupMembers, !members.isEmpty {
      RoomMark(members: members, agents: agents, size: 22)
    } else if let style = option.avatarStyle {
      AvatarView(style: style, size: 22)
    } else {
      Image(systemName: option.symbol)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(width: 22, height: 22)
    }
  }
}

struct T3ComposerDock<ModelControl: View, Accessory: View, TriggerChrome: View>: View {
  let draft: ComposerDraftContent
  let externalRevision: UInt64
  let onNativeEdit: () -> Void
  @Binding var isFocused: Bool
  var placeholder: String
  var isEditable: Bool = true
  var isBusy: Bool = false
  var isArchived: Bool = false
  var hasPendingAttachments: Bool = false
  var editingQueuedHasAttachments: Bool = false
  var queued: [T3QueuedMessageItem] = []
  var editingQueuedID: UUID? = nil
  var replyQuote: T3ComposerReplyQuote? = nil
  var pendingItems: [T3ComposerPendingItem] = []
  var isDropTargeted: Bool = false
  var statusHint: String? = nil
  var attachmentError: String? = nil
  var footer: T3ComposerFooterContext
  var voice: T3VoiceDictationController
  var editorController: T3ComposerEditorController? = nil
  var checkCanPasteImages: () -> Bool = { false }
  var textOnly: Bool = false
  var canTeach: Bool = false
  var canSteer: Bool = false
  /// Sends start a new turn right away instead of waiting for the current reply.
  var allowsConcurrentSend: Bool = false

  var onSubmit: () -> Void = {}
  var onStop: () -> Void = {}
  var onSend: () -> Void = {}
  var onSteer: () -> Void = {}
  var onTeachRoutine: () -> Void = {}
  var onAcceptMenu: () -> Bool = { false }
  var onMoveMenu: (Int) -> Void = { _ in }
  var onHistoryNavigate: (Int) -> Bool = { _ in false }
  var onEscape: () -> Bool = { false }
  var onPasteImages: () -> Bool = { false }
  var onDropFileURLs: ([URL]) -> Bool = { _ in false }
  var onChooseImages: () -> Void = {}
  var onChooseFiles: () -> Void = {}
  var onRemovePending: (UUID) -> Void = { _ in }
  var onCancelReply: () -> Void = {}
  var onPromoteQueued: (UUID) -> Void = { _ in }
  var onMoveQueued: (UUID, Int) -> Void = { _, _ in }
  var onEditQueued: (UUID) -> Void = { _ in }
  var onDeleteQueued: (UUID) -> Void = { _ in }
  var onCancelQueuedEdit: () -> Void = {}
  var onOpenWorkdir: () -> Void = {}
  var onSelectBranch: (String) -> Void = { _ in }
  var onRefreshGit: () -> Void = {}
  var isMenuOpen: () -> Bool = { false }
  @ViewBuilder var modelControl: () -> ModelControl
  @ViewBuilder var accessory: () -> Accessory
  @ViewBuilder var triggerChrome: () -> TriggerChrome

  @State private var showActions = false
  @State private var canPasteImages = false
  @State private var dropping = false

  private var queuesOnSend: Bool { isBusy && !allowsConcurrentSend }

  var body: some View {
    VStack(spacing: 8) {
      T3QueuedMessagesDock(
        items: queued, editingID: editingQueuedID, allowsPromote: !allowsConcurrentSend,
        onPromote: onPromoteQueued, onMove: onMoveQueued, onEdit: onEditQueued,
        onDelete: onDeleteQueued, onCancelEdit: onCancelQueuedEdit
      )
      .equatable()
      accessory()
      Color.clear
        .frame(height: 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottomLeading) {
          triggerChrome()
        }
        .zIndex(20)
      VStack(spacing: 8) {
        composerCard
        T3ComposerContextStrip(draftID: ObjectIdentifier(draft), footer: footer,
          onOpenWorkdir: onOpenWorkdir, onSelectBranch: onSelectBranch, onRefreshGit: onRefreshGit)
          .equatable()
      }
      .background(alignment: .top) {
        composerDockBackdrop
      }
    }
    .frame(maxWidth: Theme.Metrics.composerWidth)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Theme.Metrics.gutter)
    .dropDestination(for: URL.self) { urls, _ in
      onDropFileURLs(urls)
    } isTargeted: { dropping = $0 }
  }

  private var composerDockBackdrop: some View {
    VStack(spacing: 0) {
      LinearGradient(
        colors: [Theme.Palette.canvas.opacity(0), Theme.Palette.canvas],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 18)
      Theme.Palette.canvas
    }
    .padding(.top, -18)
    .allowsHitTesting(false)
  }

  private var composerCard: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
    let targeted = !textOnly && (isDropTargeted || dropping)
    return VStack(alignment: .leading, spacing: 8) {
      if editingQueuedID != nil {
        HStack(spacing: 8) {
          Image(systemName: "pencil")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Theme.Palette.textTertiary)
          Text("正在输入框编辑")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
          Spacer(minLength: 0)
          Button("取消", action: onCancelQueuedEdit)
            .buttonStyle(QuietHoverStyle(radius: 7))
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 6).padding(.vertical, 3)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .gSurface(Theme.Metrics.radiusRow)
        .gHairlineBorder(Theme.Metrics.radiusRow)
      }

      if let replyQuote {
        HStack(spacing: 6) {
          Image(systemName: "arrowshape.turn.up.left")
            .font(.system(size: 10))
            .foregroundStyle(Theme.Palette.textTertiary)
          QuotedMessageBlock(text: replyQuote.text, sender: replyQuote.sender)
          Spacer(minLength: 4)
          Button(action: onCancelReply) {
            Image(systemName: "xmark")
              .font(.system(size: 9, weight: .semibold))
              .foregroundStyle(Theme.Palette.textTertiary)
          }
          .buttonStyle(PressableButtonStyle())
          .help("取消引用")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .gSurface(Theme.Metrics.radiusRow)
        .gHairlineBorder(Theme.Metrics.radiusRow)
      }

      if !pendingItems.isEmpty {
        pendingStrip
      }

      T3ComposerEditorHeightHost(
        draft: draft,
        externalRevision: externalRevision,
        onNativeEdit: onNativeEdit,
        isFocused: $isFocused,
        placeholder: placeholder,
        isEditable: isEditable,
        controller: editorController,
        isMenuOpen: isMenuOpen,
        onSubmit: onSubmit,
        onAcceptMenu: onAcceptMenu,
        onMoveMenu: onMoveMenu,
        onHistoryNavigate: onHistoryNavigate,
        onEscape: onEscape,
        onPasteImages: onPasteImages,
        onDropFileURLs: onDropFileURLs
      )
      .frame(maxWidth: .infinity)

      HStack(spacing: 8) {
        if !textOnly { paperclipButton }
        Spacer(minLength: 8)
        T3ComposerModelControlLeaf { modelControl() }
        if !textOnly {
          T3ComposerVoiceButton(
            controller: voice,
            disabled: !isEditable,
            onCommitTranscript: commitTranscript
          )
        }
        T3ComposerTrailingActionsHost(
          draft: draft,
          archived: isArchived,
          hasPendingAttachments: hasPendingAttachments,
          editingQueuedHasAttachments: editingQueuedHasAttachments,
          queuesOnSend: queuesOnSend,
          canSteerAvailable: canSteer,
          isBusy: isBusy,
          editingQueuedID: editingQueuedID,
          onSteer: onSteer,
          onStop: onStop,
          onSend: onSend
        )
      }
      .frame(height: 36)

      if let statusHint, !statusHint.isEmpty {
        Text(statusHint)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
      }
      if let attachmentError, !attachmentError.isEmpty {
        Label(attachmentError, systemImage: "exclamationmark.circle")
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.danger)
      }
    }
    .padding(10)
    .background {
      shape.fill(.ultraThinMaterial)
        .overlay { shape.fill(Theme.Palette.composerGlassFill) }
        .overlay {
          RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
            .inset(by: 0.5)
            .strokeBorder(
              LinearGradient(
                colors: [Theme.Palette.composerSpecularTop, Theme.Palette.composerSpecularTop.opacity(0.0), .clear],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.22)
              ),
              lineWidth: 1
            )
            .allowsHitTesting(false)
        }
        .clipShape(shape)
        .shadow(color: Theme.Palette.composerShadowAmbient, radius: 20, y: 6)
        .shadow(color: Theme.Palette.composerShadowContact, radius: 3, y: 1)
    }
    .overlay {
      shape.strokeBorder(
        isFocused ? Theme.Palette.composerGlassFocusBorder : Theme.Palette.composerGlassBorder,
        lineWidth: 0.5
      )
      .allowsHitTesting(false)
    }
    .overlay {
      if targeted {
        shape.fill(Theme.Palette.unreadSoft)
          .overlay {
            shape.strokeBorder(
              Theme.Palette.hairlineStrong,
              style: StrokeStyle(lineWidth: 1, dash: [5, 4])
            )
          }
          .overlay {
            Label("拖放文件或文件夹以添加到聊天", systemImage: "arrow.down.doc.fill")
              .font(Theme.Typography.metaMedium)
              .foregroundStyle(Theme.Palette.textPrimary)
              .padding(.horizontal, 12).padding(.vertical, 6)
              .background(Theme.Palette.surfaceRaised, in: Capsule())
              .gHairlineBorder(999)
          }
          .allowsHitTesting(false)
          .transition(.opacity)
      }
    }
    .gAnimation(Theme.Motion.snappy, value: isFocused)
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: targeted)
  }

  private var paperclipButton: some View {
    Button {
      if !showActions { canPasteImages = checkCanPasteImages() }
      showActions.toggle()
    } label: {
      Image(systemName: "paperclip")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Theme.Palette.textPrimary)
        .frame(width: 30, height: 30)
        .contentShape(Rectangle())
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
    .help("添加附件")
    .accessibilityLabel("添加附件")
    .disabled(!isEditable)
    .popover(isPresented: $showActions, arrowEdge: .top) {
      VStack(alignment: .leading, spacing: 3) {
        Text("添加到消息")
          .font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textTertiary)
          .accessibilityAddTraits(.isHeader)
          .padding(.horizontal, 8).padding(.vertical, 4)
        actionRow("添加图片", symbol: "photo") {
          showActions = false
          onChooseImages()
        }
        actionRow("添加文件", symbol: "paperclip") {
          showActions = false
          onChooseFiles()
        }
        actionRow("粘贴图片", symbol: "clipboard") {
          showActions = false
          _ = onPasteImages()
        }
        .disabled(!canPasteImages)
        if canTeach || (queuesOnSend && canSteer) { Hairline().padding(.vertical, 3) }
        if canTeach {
          actionRow("添加常用任务", symbol: "record.circle") {
            showActions = false
            onTeachRoutine()
          }
        }
        if queuesOnSend && canSteer {
          actionRow("补充到当前回复", symbol: "arrow.turn.down.right") {
            showActions = false
            onSteer()
          }
        }
      }
      .padding(8).frame(width: 230)
    }
  }

  private func actionRow(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .frame(width: 18)
          .foregroundStyle(Theme.Palette.textSecondary)
          .accessibilityHidden(true)
        Text(title)
        Spacer(minLength: 8)
      }
      .font(Theme.Typography.metaMedium)
      .padding(.horizontal, 8).padding(.vertical, 7)
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
  }

  @ViewBuilder
  private var pendingStrip: some View {
    let images = pendingItems.filter(\.isImage)
    let files = pendingItems.filter { !$0.isImage }
    VStack(alignment: .leading, spacing: 6) {
      if !images.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(images) { item in
              pendingImage(item)
            }
          }
        }
      }
      if !files.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(files) { item in
              pendingFile(item)
            }
          }
        }
      }
    }
  }

  private func pendingImage(_ item: T3ComposerPendingItem) -> some View {
    ZStack(alignment: .topTrailing) {
      AttachmentThumbnail(id: item.id, source: thumbnailSource(item), size: 72, radius: 12) {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Theme.Palette.surface)
          .frame(width: 72, height: 72)
      }
      .gHairlineBorder(12)
      Button {
        onRemovePending(item.id)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(.white)
          .frame(width: 16, height: 16)
          .background(Color.black.opacity(0.55), in: Circle())
      }
      .buttonStyle(.plain)
      .padding(4)
      .help("移除 \(item.filename)")
      .accessibilityLabel("移除 \(item.filename)")
    }
  }

  private func pendingFile(_ item: T3ComposerPendingItem) -> some View {
    HStack(spacing: 5) {
      FeatureGlyph(symbol: fileSymbol(item.filename), size: 18)
      Text(item.filename)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textPrimary)
        .lineLimit(1)
      Button {
        onRemovePending(item.id)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      .buttonStyle(PressableButtonStyle())
      .help("移除 \(item.filename)")
    }
    .padding(.horizontal, 8).padding(.vertical, 4)
    .gSurface(Theme.Metrics.radiusChip)
    .gHairlineBorder(Theme.Metrics.radiusChip)
  }

  private func commitTranscript(_ transcript: String) {
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let text = draft.text
    let separator = text.isEmpty || text.hasSuffix(" ") || text.hasSuffix("\n") ? "" : " "
    draft.text = text + separator + trimmed
    editorController?.setTextAndMoveCursorToEnd(draft.text)
  }

  private func thumbnailSource(_ item: T3ComposerPendingItem) -> AttachmentThumbnailCache.Source {
    if let data = item.stagedData { return .staged(data) }
    if let url = item.fileURL { return .file(url) }
    return .staged(Data())
  }

  private func fileSymbol(_ name: String) -> String {
    let ext = (name as NSString).pathExtension.lowercased()
    if ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext) { return "photo.fill" }
    if ["mp3", "wav", "aac", "m4a"].contains(ext) { return "waveform" }
    if ["mp4", "mov", "m4v"].contains(ext) { return "film.fill" }
    if ext == "pdf" { return "doc.richtext.fill" }
    return "doc.fill"
  }
}

private struct T3ComposerContextStrip: View, Equatable {
  let draftID: ObjectIdentifier
  let footer: T3ComposerFooterContext
  let onOpenWorkdir: () -> Void
  let onSelectBranch: (String) -> Void
  let onRefreshGit: () -> Void

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.draftID == rhs.draftID && lhs.footer == rhs.footer
  }

  var body: some View {
    HStack(spacing: 10) {
      Button(action: onOpenWorkdir) {
        HStack(spacing: 5) {
          Image(systemName: "internaldrive")
            .font(.system(size: 10, weight: .medium))
          Text("本地工作副本 · \(footer.workdirLabel.isEmpty ? footer.workdirPath : footer.workdirLabel)")
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.Palette.textTertiary)
        .padding(.horizontal, 6)
        .frame(height: 22)
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      }
      .buttonStyle(QuietHoverStyle(radius: 6))
      .help(footer.workdirPath)

      Spacer(minLength: 8)

      if footer.isGitRepo {
        Menu {
          ForEach(footer.localBranches, id: \.self) { branch in
            Button {
              onSelectBranch(branch)
            } label: {
              if branch == footer.branchName {
                Label(branch, systemImage: "checkmark")
              } else {
                Text(branch)
              }
            }
            .disabled(branch == footer.branchName)
          }
          if !footer.localBranches.isEmpty { Divider() }
          Button("刷新分支状态", systemImage: "arrow.clockwise", action: onRefreshGit)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch")
              .font(.system(size: 10, weight: .medium))
            Text(footer.branchName ?? "分支")
              .lineLimit(1)
          }
          .font(.system(size: 11))
          .foregroundStyle(Theme.Palette.textTertiary)
          .padding(.horizontal, 6)
          .frame(height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("切换分支")
      }
    }
    .frame(height: 26)
    .padding(.horizontal, 10)
  }
}

private struct T3ComposerSendGlyph: View {
  let canSend: Bool
  var isEditing: Bool = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Image(systemName: isEditing ? "checkmark" : "arrow.up")
      .font(.system(size: 12.5, weight: .bold))
      .symbolEffect(.bounce, value: canSend)
      .symbolEffectsRemoved(reduceMotion || !canSend)
      .foregroundStyle(canSend ? Theme.Palette.canvas : Theme.Palette.textTertiary)
      .frame(width: 28, height: 28)
      .background(canSend ? Theme.Palette.textPrimary : Theme.Palette.composerControl, in: Circle())
      .contentShape(Circle())
      .scaleEffect(reduceMotion ? 1 : (canSend ? 1 : 0.94))
      .opacity(canSend ? 1 : 0.72)
      .gAnimation(Theme.Motion.pop, value: canSend)
  }
}

/// Owns editor height so a newline never re-evaluates `T3ComposerDock.body`.
private struct T3ComposerEditorHeightHost: View {
  let draft: ComposerDraftContent
  let externalRevision: UInt64
  let onNativeEdit: () -> Void
  @Binding var isFocused: Bool
  var placeholder: String
  var isEditable: Bool
  var controller: T3ComposerEditorController?
  var isMenuOpen: () -> Bool
  var onSubmit: () -> Void
  var onAcceptMenu: () -> Bool
  var onMoveMenu: (Int) -> Void
  var onHistoryNavigate: (Int) -> Bool
  var onEscape: () -> Bool
  var onPasteImages: () -> Bool
  var onDropFileURLs: ([URL]) -> Bool
  @State private var measuredHeight: CGFloat = 48

  var body: some View {
    T3ComposerEditorLeaf(
      draft: draft,
      externalRevision: externalRevision,
      onNativeEdit: onNativeEdit,
      measuredHeight: $measuredHeight,
      isFocused: $isFocused,
      placeholder: placeholder,
      isEditable: isEditable,
      controller: controller,
      isMenuOpen: isMenuOpen,
      onSubmit: onSubmit,
      onAcceptMenu: onAcceptMenu,
      onMoveMenu: onMoveMenu,
      onHistoryNavigate: onHistoryNavigate,
      onEscape: onEscape,
      onPasteImages: onPasteImages,
      onDropFileURLs: onDropFileURLs
    )
    .equatable()
    .frame(height: measuredHeight)
    .onAppear {
      if measuredHeight < 48 { measuredHeight = 48 }
    }
  }
}

/// Native editor host. Equality ignores send-button state so 0→1 keystrokes do not
/// rebuild `T3ComposerTextView`.
private struct T3ComposerEditorLeaf: View, Equatable {
  let draft: ComposerDraftContent
  let externalRevision: UInt64
  let onNativeEdit: () -> Void
  @Binding var measuredHeight: CGFloat
  @Binding var isFocused: Bool
  var placeholder: String
  var isEditable: Bool
  var controller: T3ComposerEditorController?
  var isMenuOpen: () -> Bool
  var onSubmit: () -> Void
  var onAcceptMenu: () -> Bool
  var onMoveMenu: (Int) -> Void
  var onHistoryNavigate: (Int) -> Bool
  var onEscape: () -> Bool
  var onPasteImages: () -> Bool
  var onDropFileURLs: ([URL]) -> Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.draft === rhs.draft
      && lhs.externalRevision == rhs.externalRevision
      && lhs.placeholder == rhs.placeholder
      && lhs.isEditable == rhs.isEditable
  }

  var body: some View {
    T3ComposerTextView(
      draft: draft,
      externalRevision: externalRevision,
      onNativeEdit: onNativeEdit,
      measuredHeight: $measuredHeight,
      isFocused: $isFocused,
      placeholder: placeholder,
      isEditable: isEditable,
      minHeight: 48,
      maxHeight: 208,
      controller: controller,
      isMenuOpen: isMenuOpen,
      onSubmit: onSubmit,
      onAcceptMenu: onAcceptMenu,
      onMoveMenu: onMoveMenu,
      onHistoryNavigate: onHistoryNavigate,
      onEscape: onEscape,
      onPasteImages: onPasteImages,
      onDropFileURLs: onDropFileURLs
    )
  }
}

/// Pass-through so a parent rebuild caused by `canSend` still diffs the model picker
/// as its own leaf. The conversation composer marks the trigger Equatable.
private struct T3ComposerModelControlLeaf<Content: View>: View {
  @ViewBuilder var content: () -> Content

  var body: some View { content() }
}

/// Observes only empty↔non-empty draft changes so send chrome updates without rebuilding the dock.
private struct T3ComposerTrailingActionsHost: View {
  let draft: ComposerDraftContent
  var archived: Bool
  var hasPendingAttachments: Bool
  var editingQueuedHasAttachments: Bool
  var queuesOnSend: Bool
  var canSteerAvailable: Bool
  var isBusy: Bool
  var editingQueuedID: UUID?
  var onSteer: () -> Void
  var onStop: () -> Void
  var onSend: () -> Void

  private var canSend: Bool {
    if archived { return false }
    let hasText = draft.hasNonEmptyText
    if editingQueuedID != nil { return hasText || editingQueuedHasAttachments }
    return hasText || hasPendingAttachments
  }

  var body: some View {
    T3ComposerTrailingActions(
      queuesOnSend: queuesOnSend,
      canSteer: canSteerAvailable && canSend,
      canSend: canSend,
      isBusy: isBusy,
      editingQueuedID: editingQueuedID,
      onSteer: onSteer,
      onStop: onStop,
      onSend: onSend
    )
  }
}

/// Send / steer / stop cluster. Empty→non-empty typing invalidates only this leaf.
private struct T3ComposerTrailingActions: View {
  var queuesOnSend: Bool
  var canSteer: Bool
  var canSend: Bool
  var isBusy: Bool
  var editingQueuedID: UUID?
  var onSteer: () -> Void
  var onStop: () -> Void
  var onSend: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      if queuesOnSend && canSteer && canSend && editingQueuedID == nil {
        Button(action: onSteer) {
          Label("补充", systemImage: "arrow.turn.down.right")
            .font(Theme.Typography.metaMedium)
            .fixedSize()
        }
        .buttonStyle(QuietChipStyle())
        .frame(height: 28)
        .help("立即补充到当前回复")
        .accessibilityLabel("立即补充到当前回复")
      }
      if isBusy {
        Button(action: onStop) {
          Image(systemName: "stop.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.white)
            .frame(width: 28, height: 28)
        }
        .buttonStyle(PressableButtonStyle(scale: 0.92))
        .background(Theme.Palette.stopRed, in: Circle())
        .help("停止这次回复")
        .accessibilityLabel("停止这次回复")
      }
      if !queuesOnSend || canSend || editingQueuedID != nil {
        Button(action: onSend) {
          T3ComposerSendGlyph(canSend: canSend, isEditing: editingQueuedID != nil)
        }
        .buttonStyle(PressableButtonStyle(scale: 0.92))
        .disabled(!canSend)
        .accessibilityLabel(editingQueuedID != nil ? "保存修改" : (queuesOnSend ? "加入队列" : "发送"))
        .help(editingQueuedID != nil ? "保存排队消息（Return）" : (queuesOnSend ? "加入队列（Return，⇧Return 换行）" : "发送（Return，⇧Return 换行）"))
      }
    }
  }
}
