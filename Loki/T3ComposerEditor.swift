import AppKit
@_spi(Composer) import LokiCore
import SwiftUI

@MainActor @Observable
final class T3ComposerEditorController {
  @ObservationIgnored fileprivate weak var textView: T3NSTextView?

  func focus() {
    guard let textView else { return }
    textView.window?.makeFirstResponder(textView)
  }

  func replaceUTF16Range(_ range: NSRange, with replacement: String) {
    textView?.replaceUTF16Range(range, with: replacement)
  }

  func setTextAndMoveCursorToEnd(_ text: String) {
    setText(text, moveCursorToEnd: true)
  }

  func setText(_ text: String, moveCursorToEnd: Bool, notify: Bool = true) {
    textView?.setPlainText(text, moveCursorToEnd: moveCursorToEnd, notify: notify)
  }

  func clearAfterSend() {
    textView?.setPlainText("", moveCursorToEnd: true, notify: false)
  }

  func insertNewlineAtCursor() {
    textView?.insertNewlineIgnoringFieldEditor(nil)
  }

  func currentCursorUTF16() -> Int {
    guard let textView else { return 0 }
    return textView.selectedRange().location
  }
}

struct T3ComposerTextView: NSViewRepresentable {
  let draft: ComposerDraftContent
  let externalRevision: UInt64
  let onNativeEdit: () -> Void
  @Binding var measuredHeight: CGFloat
  @Binding var isFocused: Bool
  var placeholder: String
  var isEditable: Bool = true
  var minHeight: CGFloat = 48
  var maxHeight: CGFloat = 208
  var controller: T3ComposerEditorController? = nil
  var isMenuOpen: () -> Bool = { false }
  var onSubmit: () -> Void
  var onAcceptMenu: () -> Bool
  var onMoveMenu: (Int) -> Void
  var onHistoryNavigate: (Int) -> Bool
  var onEscape: () -> Bool
  var onPasteImages: () -> Bool
  var onDropFileURLs: ([URL]) -> Bool

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = T3ComposerScrollView()
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.backgroundColor = .clear
    scroll.focusRingType = .none

    let textView = T3NSTextView()
    textView.delegate = context.coordinator
    textView.applyPlaceholder(placeholder)
    textView.minHeight = minHeight
    textView.maxHeight = maxHeight
    textView.isEditable = isEditable
    textView.isSelectable = true
    textView.string = draft.text
    textView.applyTypingStyle()
    textView.syncMeasuredHeight()
    context.coordinator.textView = textView
    context.coordinator.bind(textView)
    controller?.textView = textView
    scroll.documentView = textView
    let initialWidth = max(200, scroll.contentSize.width)
    textView.frame = NSRect(x: 0, y: 0, width: initialWidth, height: minHeight)
    textView.minSize = NSSize(width: initialWidth, height: minHeight)
    textView.maxSize = NSSize(width: initialWidth, height: CGFloat.greatestFiniteMagnitude)
    textView.textContainer?.containerSize = NSSize(
      width: max(1, initialWidth - textView.textContainerInset.width * 2),
      height: CGFloat.greatestFiniteMagnitude)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    let previous = context.coordinator.parent
    let replaced = previous.draft !== draft || previous.externalRevision != externalRevision
    context.coordinator.parent = self
    guard let textView = scroll.documentView as? T3NSTextView else { return }
    context.coordinator.textView = textView
    controller?.textView = textView
    let boundsChanged = textView.minHeight != minHeight || textView.maxHeight != maxHeight
    textView.minHeight = minHeight
    textView.maxHeight = maxHeight
    if textView.isEditable != isEditable { textView.isEditable = isEditable }
    textView.applyPlaceholder(placeholder)
    var textChanged = false
    if replaced, !textView.hasMarkedText(), textView.string != draft.text {
      context.coordinator.isUpdatingFromSwiftUI = true
      defer { context.coordinator.isUpdatingFromSwiftUI = false }
      let selected = draft.text.utf16.count
      textView.string = draft.text
      textView.applyTypingStyle()
      textView.setSelectedRange(NSRange(location: selected, length: 0))
      textView.needsDisplay = true
      textChanged = true
    }
    if textChanged || boundsChanged {
      textView.syncMeasuredHeight()
    }
  }

  @MainActor
  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: T3ComposerTextView
    weak var textView: T3NSTextView?
    var isUpdatingFromSwiftUI = false

    init(parent: T3ComposerTextView) {
      self.parent = parent
    }

    func bind(_ textView: T3NSTextView) {
      textView.isMenuOpen = { [weak self] in self?.parent.isMenuOpen() ?? false }
      textView.onSubmit = { [weak self] in self?.parent.onSubmit() }
      textView.onAcceptMenu = { [weak self] in self?.parent.onAcceptMenu() ?? false }
      textView.onMoveMenu = { [weak self] delta in self?.parent.onMoveMenu(delta) }
      textView.onHistoryNavigate = { [weak self] delta in self?.parent.onHistoryNavigate(delta) ?? false }
      textView.onEscape = { [weak self] in self?.parent.onEscape() ?? false }
      textView.onPasteImages = { [weak self] in self?.parent.onPasteImages() ?? false }
      textView.onDropFileURLs = { [weak self] urls in self?.parent.onDropFileURLs(urls) ?? false }
      textView.onMeasuredHeight = { [weak self] height in
        guard let self else { return }
        if abs(self.parent.measuredHeight - height) > 0.5 {
          self.parent.measuredHeight = height
        }
      }
      textView.onFocusChange = { [weak self] focused in
        guard let self, self.parent.isFocused != focused else { return }
        self.parent.isFocused = focused
      }
    }

    func textDidChange(_ notification: Notification) {
      guard !isUpdatingFromSwiftUI, let view = notification.object as? T3NSTextView,
        !view.hasMarkedText() else { return }
      let value = view.string
      let cursor = view.selectedRange().location
      guard parent.draft.text != value else {
        parent.draft.moveCursor(toUTF16: cursor)
        return
      }
      parent.draft.updateFromEditor(value, cursorUTF16: cursor)
      parent.onNativeEdit()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
      guard !isUpdatingFromSwiftUI, let view = notification.object as? T3NSTextView,
        !view.hasMarkedText(), parent.draft.text == view.string else { return }
      parent.draft.moveCursor(toUTF16: view.selectedRange().location)
    }

    func textDidBeginEditing(_ notification: Notification) {
      guard !isUpdatingFromSwiftUI else { return }
      parent.isFocused = true
    }

    func textDidEndEditing(_ notification: Notification) {
      guard !isUpdatingFromSwiftUI else { return }
      parent.isFocused = false
    }
  }
}

private final class T3ComposerScrollView: NSScrollView {
  override var acceptsFirstResponder: Bool { false }

  override func layout() {
    super.layout()
    let width = contentSize.width
    guard width > 1, let textView = documentView as? T3NSTextView else { return }
    guard abs(textView.frame.size.width - width) > 0.5 else { return }
    textView.frame.size.width = width
    textView.minSize = NSSize(width: width, height: textView.minHeight)
    textView.maxSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    let containerWidth = max(1, width - textView.textContainerInset.width * 2)
    if let container = textView.textContainer, abs(container.containerSize.width - containerWidth) > 0.5 {
      container.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
    }
    textView.syncMeasuredHeight()
  }
}

private final class T3TokenLayoutManager: NSLayoutManager {
  override func fillBackgroundRectArray(
    _ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
    forCharacterRange charRange: NSRange, color: NSColor
  ) {
    guard color == NSColor(Theme.Palette.unreadSoft) || color == NSColor(Theme.Palette.selection) else {
      super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
      return
    }
    color.setFill()
    for rect in UnsafeBufferPointer(start: rectArray, count: rectCount) {
      NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
    }
  }
}

final class T3NSTextView: NSTextView, @preconcurrency NSTextStorageDelegate {
  private var cachedPlaceholderAttrs: [NSAttributedString.Key: Any]?
  private var cachedTypingAttrs: [NSAttributedString.Key: Any]?
  private var tokenStyle: ComposerTokenStyle?
  private var pendingEdit: NSRange?
  private var themePending = false

  func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
    range editedRange: NSRange, changeInLength delta: Int) {
    guard editedMask.contains(.editedCharacters) else { return }
    // A paste, multi-selection or IME commit may span more than the final caret paragraph.
    if let previous = pendingEdit {
      let start = min(previous.location, editedRange.location)
      let end = min(textStorage.length, max(NSMaxRange(editedRange), NSMaxRange(previous) + max(delta, 0)))
      pendingEdit = NSRange(location: start, length: end - start)
    } else {
      pendingEdit = editedRange
    }
  }

  private func deletePreviousToken() -> Bool {
    let selection = selectedRange()
    guard isEditable, selectedRanges.count == 1, selection.length == 0,
      let storage = textStorage, selection.location > 0, selection.location <= storage.length
    else { return false }
    let caret = selection.location
    let space = (storage.string as NSString).character(at: caret - 1) == 0x20
    let end = space ? caret - 1 : caret
    guard let token = tokenStyle?.tokenEnding(at: end, in: storage) else {
      return false
    }
    replaceUTF16Range(NSRange(location: token.location, length: caret - token.location), with: "")
    return true
  }

  var placeholder = ""
  var minHeight: CGFloat = 48
  var maxHeight: CGFloat = 208
  var isMenuOpen: () -> Bool = { false }
  var onSubmit: () -> Void = {}
  var onAcceptMenu: () -> Bool = { false }
  var onMoveMenu: (Int) -> Void = { _ in }
  var onHistoryNavigate: (Int) -> Bool = { _ in false }
  var onEscape: () -> Bool = { false }
  var onPasteImages: () -> Bool = { false }
  var onDropFileURLs: ([URL]) -> Bool = { _ in false }
  var onMeasuredHeight: (CGFloat) -> Void = { _ in }
  var onFocusChange: (Bool) -> Void = { _ in }

  private var lastPublishedHeight: CGFloat = 0
  private var heightPublishScheduled = false

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    super.init(frame: frameRect, textContainer: container)
    configureChrome()
  }

  convenience init() {
    let storage = NSTextStorage()
    let layoutManager = T3TokenLayoutManager()
    let container = NSTextContainer(size: NSSize(width: 316, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    container.heightTracksTextView = false
    layoutManager.addTextContainer(container)
    storage.addLayoutManager(layoutManager)
    self.init(frame: NSRect(x: 0, y: 0, width: 320, height: 48), textContainer: container)
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    configureChrome()
  }

  func configureChrome() {
    textStorage?.delegate = self
    isRichText = false
    allowsUndo = true
    importsGraphics = false
    isAutomaticQuoteSubstitutionEnabled = false
    isAutomaticDashSubstitutionEnabled = false
    isAutomaticTextReplacementEnabled = false
    isAutomaticSpellingCorrectionEnabled = false
    isContinuousSpellCheckingEnabled = false
    isGrammarCheckingEnabled = false
    smartInsertDeleteEnabled = false
    drawsBackground = false
    backgroundColor = .clear
    insertionPointColor = NSColor(Theme.Palette.textPrimary)
    font = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
    textColor = NSColor(Theme.Palette.textPrimary)
    textContainerInset = NSSize(width: 2, height: 6)
    isHorizontallyResizable = false
    isVerticallyResizable = true
    autoresizingMask = [.width]
    minSize = NSSize(width: 0, height: minHeight)
    maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textContainer?.widthTracksTextView = true
    textContainer?.heightTracksTextView = false
    textContainer?.lineFragmentPadding = 2
    let initialWidth = max(200, frame.width - textContainerInset.width * 2)
    textContainer?.containerSize = NSSize(width: initialWidth, height: CGFloat.greatestFiniteMagnitude)
    isAutomaticLinkDetectionEnabled = false
    usesFindBar = false
    setAccessibilityLabel("消息")
    setAccessibilityRole(.textArea)
    registerForDraggedTypes([.fileURL])
    applyTypingStyle()
  }

  func applyPlaceholder(_ value: String) {
    if placeholder != value {
      placeholder = value
      setAccessibilityPlaceholderValue(value)
      needsDisplay = true
    }
  }

  private var wasEmpty = true

  func applyTypingStyle() {
    guard !hasMarkedText() else { themePending = true; return }
    themePending = false
    wasEmpty = textStorage?.length == 0
    pendingEdit = nil
    if cachedTypingAttrs == nil {
      let style = NSMutableParagraphStyle()
      style.lineSpacing = 4
      let font = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
      let ink = NSColor(Theme.Palette.textPrimary)
      cachedTypingAttrs = [.font: font, .foregroundColor: ink, .paragraphStyle: style]
      tokenStyle = ComposerTokenStyle(ink: ink, link: NSColor(Theme.Palette.link),
        mention: NSColor(Theme.Palette.unreadSoft), skill: NSColor(Theme.Palette.selection))
      insertionPointColor = ink
      self.font = font
      defaultParagraphStyle = style
    }
    guard let attrs = cachedTypingAttrs else { return }
    typingAttributes = attrs
    if let storage = textStorage, storage.length > 0 {
      storage.beginEditing()
      storage.addAttributes(attrs, range: NSRange(location: 0, length: storage.length))
      tokenStyle?.apply(to: storage)
      storage.endEditing()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    cachedPlaceholderAttrs = nil
    cachedTypingAttrs = nil
    applyTypingStyle()
    needsDisplay = true
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    if ok { onFocusChange(true) }
    return ok
  }

  override func resignFirstResponder() -> Bool {
    let ok = super.resignFirstResponder()
    if ok { onFocusChange(false) }
    return ok
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
    let attrs: [NSAttributedString.Key: Any]
    if let cachedPlaceholderAttrs {
      attrs = cachedPlaceholderAttrs
    } else {
      let style = NSMutableParagraphStyle()
      style.lineSpacing = 4
      let built: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: Theme.Typography.bodySize),
        .foregroundColor: NSColor(Theme.Palette.textTertiary),
        .paragraphStyle: style,
      ]
      cachedPlaceholderAttrs = built
      attrs = built
    }
    let padding = textContainer?.lineFragmentPadding ?? 0
    let origin = NSPoint(x: textContainerInset.width + padding, y: textContainerInset.height)
    placeholder.draw(at: origin, withAttributes: attrs)
  }

  override func keyDown(with event: NSEvent) {
    if hasMarkedText() {
      super.keyDown(with: event)
      return
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      .subtracting([.numericPad, .function, .capsLock])
    let noMods = flags.isEmpty
    switch event.keyCode {
    case 51:
      if noMods, deletePreviousToken() { return }
    case 36, 76:
      if flags == .shift {
        insertNewlineIgnoringFieldEditor(nil)
        return
      }
      if noMods {
        if isMenuOpen(), onAcceptMenu() { return }
        onSubmit()
        return
      }
    case 126:
      if noMods {
        if isMenuOpen() {
          onMoveMenu(-1)
          return
        }
        if isOnFirstLine(), onHistoryNavigate(-1) { return }
      }
    case 125:
      if noMods {
        if isMenuOpen() {
          onMoveMenu(1)
          return
        }
        if isOnLastLine(), onHistoryNavigate(1) { return }
      }
    case 48:
      if noMods, isMenuOpen(), onAcceptMenu() { return }
    case 53:
      if onEscape() { return }
    default:
      break
    }
    super.keyDown(with: event)
  }

  override func paste(_ sender: Any?) {
    if onPasteImages() { return }
    super.paste(sender)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    if !fileURLs(from: sender).isEmpty { return .copy }
    return super.draggingEntered(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    if !fileURLs(from: sender).isEmpty { return .copy }
    return super.draggingUpdated(sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let urls = fileURLs(from: sender)
    if !urls.isEmpty, onDropFileURLs(urls) { return true }
    return super.performDragOperation(sender)
  }

  override func didChangeText() {
    super.didChangeText()
    guard !hasMarkedText(), let storage = textStorage else { return }
    let empty = storage.length == 0
    if themePending {
      applyTypingStyle()
    } else if let edit = pendingEdit {
      pendingEdit = nil
      tokenStyle?.apply(to: storage, edit: edit)
    }
    if empty != wasEmpty { needsDisplay = true }
    wasEmpty = empty
    syncMeasuredHeight()
  }

  func replaceUTF16Range(_ range: NSRange, with replacement: String) {
    let utf16 = (string as NSString)
    let max = utf16.length
    let location = min(max, range.location)
    let length = min(range.length, max - location)
    let safe = NSRange(location: location, length: length)
    if shouldChangeText(in: safe, replacementString: replacement) {
      replaceCharacters(in: safe, with: replacement)
      didChangeText()
      let cursor = location + (replacement as NSString).length
      setSelectedRange(NSRange(location: cursor, length: 0))
    }
  }

  func setPlainText(_ text: String, moveCursorToEnd: Bool, notify: Bool = true) {
    let coordinator = delegate as? T3ComposerTextView.Coordinator
    let previousSuppress = coordinator?.isUpdatingFromSwiftUI ?? false
    if !notify { coordinator?.isUpdatingFromSwiftUI = true }
    defer { if !notify { coordinator?.isUpdatingFromSwiftUI = previousSuppress } }
    string = text
    applyTypingStyle()
    let cursor = moveCursorToEnd ? text.utf16.count : 0
    setSelectedRange(NSRange(location: cursor, length: 0))
    if notify {
      didChangeText()
    } else {
      wasEmpty = text.isEmpty
      pendingEdit = nil
      syncMeasuredHeight()
    }
    needsDisplay = true
  }

  func syncMeasuredHeight() {
    guard !hasMarkedText() else { return }
    // Fast path: when TextKit already laid out the glyphs (most single-line edits),
    // measure inline and skip allocating a Task if height did not change.
    if let layoutManager, let storage = textStorage,
      storage.length == 0 || layoutManager.firstUnlaidCharacterIndex() >= storage.length
    {
      let height = clampedHeight()
      guard abs(height - lastPublishedHeight) > 0.5 else { return }
      lastPublishedHeight = height
      if !heightPublishScheduled {
        heightPublishScheduled = true
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.heightPublishScheduled = false
          self.onMeasuredHeight(self.lastPublishedHeight)
        }
      }
      return
    }
    guard !heightPublishScheduled else { return }
    heightPublishScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.heightPublishScheduled = false
      guard !self.hasMarkedText() else { return }
      let height = self.clampedHeight()
      guard abs(height - self.lastPublishedHeight) > 0.5 else { return }
      self.lastPublishedHeight = height
      self.onMeasuredHeight(height)
    }
  }

  private func clampedHeight() -> CGFloat {
    guard let layoutManager, let container = textContainer else { return minHeight }
    guard let storage = textStorage, storage.length > 0 else { return minHeight }
    // AppKit often laid out the caret already. Only lay out the visible height budget
    // when a fragment is still invalid, even for a very long pasted document.
    if layoutManager.firstUnlaidCharacterIndex() < storage.length {
      layoutManager.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0,
        width: container.containerSize.width, height: maxHeight), in: container)
    }
    let used = layoutManager.usedRect(for: container)
    let raw = ceil(used.height + textContainerInset.height * 2)
    return min(max(raw, minHeight), maxHeight)
  }

  private func isOnFirstLine() -> Bool {
    let selection = selectedRange()
    guard selection.length == 0 else { return false }
    let text = string as NSString
    let cursor = min(max(0, selection.location), text.length)
    return text.rangeOfCharacter(from: CharacterSet(charactersIn: "\r\n"), options: [],
      range: NSRange(location: 0, length: cursor)).location == NSNotFound
  }

  private func isOnLastLine() -> Bool {
    let selection = selectedRange()
    guard selection.length == 0 else { return false }
    let text = string as NSString
    let cursor = min(max(0, selection.location), text.length)
    return text.rangeOfCharacter(from: CharacterSet(charactersIn: "\r\n"), options: [],
      range: NSRange(location: cursor, length: text.length - cursor)).location == NSNotFound
  }

  private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
    let pb = sender.draggingPasteboard
    let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    return urls ?? []
  }
}
