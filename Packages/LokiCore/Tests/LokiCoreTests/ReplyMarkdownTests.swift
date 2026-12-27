import Foundation
import Testing

@testable import LokiCore

/// Markdown itself is rendered by `MarkdownView`; what stays ours is which
/// links a reply may open.
@MainActor struct ReplyMarkdownTests {
  @Test func localFilesStayWithinCanonicalRoots() throws {
    let fm = FileManager.default
    // A temporary directory would itself be an allowed root, masking sibling escapes.
    let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(".loki-test-\(UUID())")
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("workspace")
    let sibling = base.appendingPathComponent("workspace2/foo")
    let file = root.appendingPathComponent("My File.swift")
    let binary = root.appendingPathComponent("tool")
    let bundle = root.appendingPathComponent("Demo.app/Contents/data.txt")
    let key = root.appendingPathComponent(".ssh/id")
    for item in [file, sibling, binary, bundle, key] {
      try fm.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: item)
    }
    for item in [binary, file] {
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
    }
    let escape = root.appendingPathComponent("escape")
    try fm.createSymbolicLink(at: escape, withDestinationURL: sibling)
    func target(_ value: String) -> ReplyMarkdown.LocalFileTarget? {
      ReplyMarkdown.localFileTarget(value, workspaceRoot: root.path)
    }
    for (suffix, start, end) in [(":42", 42, nil), (":42-58", 42, 58), ("#L10", 10, nil), ("#L10-L20", 10, 20)] {
      let result = try #require(target(file.path + suffix))
      #expect(result.line == start)
      #expect(result.endLine == end)
      #expect(result.displayLabel == "My File.swift:\(start)" + (end.map { "-\($0)" } ?? ""))
      #expect(!result.isImage)
    }
    #expect(target(file.absoluteString)?.displayLabel == "My File.swift")
    #expect(target("file://localhost" + file.path + "#L3")?.line == 3)
    #expect(ReplyMarkdown.localFileTarget(sibling.path, workspaceRoot: "",
      allowedExtraRoots: [sibling.deletingLastPathComponent().path]) != nil)
    for invalid in [
      "", "/etc/passwd", "~/.ssh/id", key.path, sibling.path, escape.path, bundle.path, binary.path,
      root.path, file.path + "\0", file.absoluteString + "%00", file.path + ":0", file.path + "#L5-L4",
      "https://example.org/image.png", "file://remote" + file.path, root.path + "/missing",
    ] {
      #expect(target(invalid) == nil, "\(invalid)")
    }
  }

  @Test func tableFileAndImageLinksRoundTripAndRevalidate() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["Sample File.swift", "预览 & 图.png"] {
      let file = root.appendingPathComponent(name)
      try Data().write(to: file)
      let path = file.path + (name.hasSuffix(".swift") ? ":12-14" : "")
      let target = try #require(ReplyMarkdown.localFileTarget(path, workspaceRoot: root.path))
      let link = try #require(LocalReplyLink.encode(target).flatMap { URL(string: $0) })
      #expect(LocalReplyLink.resolve(link, root: root.path) == target)
      #expect(target.isImage == name.hasSuffix(".png"))
      try FileManager.default.removeItem(at: file)
      #expect(LocalReplyLink.resolve(link, root: root.path) == nil)
    }
  }

  @Test func temporaryImagesNeedNoWorkspace() throws {
    let image = URL(fileURLWithPath: "/tmp/\(UUID()) shot.PNG")
    try Data().write(to: image)
    defer { try? FileManager.default.removeItem(at: image) }
    let result = try #require(ReplyMarkdown.localFileTarget(image.absoluteString, workspaceRoot: ""))
    #expect(result.isImage)
    #expect(result.url.path == "/private/tmp/" + image.lastPathComponent)
    #expect(result.displayLabel == image.lastPathComponent)
  }

  @Test func ordinaryWebAndMailLinksAreAllowed() throws {
    #expect(ReplyMarkdown.isAllowedLink(try #require(URL(string: "https://example.com"))))
    #expect(ReplyMarkdown.isAllowedLink(try #require(URL(string: "http://example.com/a/b"))))
    #expect(ReplyMarkdown.isAllowedLink(try #require(URL(string: "mailto:someone@example.com"))))
  }

  /// A model writes the `href`; the reply must not be able to launch anything
  /// the app has no business launching.
  @Test func everyOtherSchemeIsRefused() throws {
    for target in [
      "file:///etc/passwd",
      "javascript:alert(1)",
      "data:text/html,<script>alert(1)</script>",
      "ssh://host",
      "x-grollia://run?cmd=rm",
    ] {
      #expect(!ReplyMarkdown.isAllowedLink(try #require(URL(string: target))), "\(target)")
    }
  }

  /// A web URL with no host cannot be opened, so it is not allowed either.
  @Test func aSchemeWithoutAHostIsRefused() throws {
    #expect(!ReplyMarkdown.isAllowedLink(try #require(URL(string: "https://"))))
    #expect(!ReplyMarkdown.isAllowedLink(try #require(URL(string: "http:///path"))))
  }

  @Test func libraryKeepsMarkdownLabelsReferencesAndBareWebLinks() {
    let source = """
      [**Reader** manual](https://docs.example/guide_(v2)) and https://example.org/demo.
      The [reference][site] and its duplicate <https://example.net/manual>.

      [site]: https://example.net/manual
      """
    let links = ReplyMarkdown.libraryLinks(in: source, markdown: true)
    #expect(links.map(\.title) == ["Reader manual", "example.org", "reference"])
    #expect(links.map { $0.url.absoluteString } == [
      "https://docs.example/guide_(v2)", "https://example.org/demo", "https://example.net/manual",
    ])
  }

  @Test func libraryIgnoresCodeAndNonWebDestinations() {
    let source = """
      `https://example.com/inline`

      ~~~
      curl https://example.com/fence
      ~~~

      [file](file:///etc/hosts) [mail](mailto:test@example.com)
      [invalid](https:///hostless) [credentials](https://someone:secret@example.com)
      [script](javascript:void(0)) [valid](http://example.com/ok)
      """
    #expect(ReplyMarkdown.libraryLinks(in: source, markdown: true).map(\.title) == ["valid"])
  }

  @Test func libraryPlainTextUsesStableOpaqueFavoriteKeysPerAddress() throws {
    let plain = "Read https://example.com/a?key=secret and https://example.com/b. Contact person@example.com."
    let links = ReplyMarkdown.libraryLinks(in: plain, markdown: false)
    #expect(links.map(\.title) == ["example.com", "example.com"])
    let first = try #require(links.first)
    let other = try #require(links.last)
    #expect(first.addressKey.count == 64)
    #expect(!first.addressKey.contains("secret"))
    #expect(first.addressKey != other.addressKey)
    let savedAgain = ReplyMarkdown.libraryLinks(in: "[Label](https://example.com/a?key=secret)", markdown: true)
    #expect(savedAgain.first?.addressKey == first.addressKey)
  }

  @Test func libraryNormalizesEquivalentOriginsWithoutMergingDistinctDestinations() throws {
    func link(_ value: String) throws -> ReplyMarkdown.LibraryLink {
      try #require(ReplyMarkdown.libraryLinks(in: "[Page](\(value))", markdown: true).first)
    }
    let origin = try link("https://example.com/")
    let equivalent = try link("HTTPS://EXAMPLE.COM:443")
    #expect(origin.addressKey != equivalent.addressKey)
    #expect(origin.destinationKey == equivalent.destinationKey)
    let distinct = try [
      "http://example.com/", "https://example.com:444/", "https://example.com/#heading",
      "https://example.com/?mode=preview", "https://example.com/a",
      "https://example.com/A", "https://example.com/a/",
      "https://example.com/?a=one&b=two", "https://example.com/?b=two&a=one",
    ].map(link)
    #expect(Set((distinct + [origin]).map(\.destinationKey)).count == distinct.count + 1)
  }

  @Test func groupedLibraryLinksKeepEachSourceAndUpgradeLegacyFavorites() throws {
    let original = try #require(ReplyMarkdown.libraryLinks(
      in: "[Reader manual](HTTPS://EXAMPLE.COM:443)", markdown: true).first)
    let rawURL = try #require(ReplyMarkdown.libraryLinks(in: "https://example.com/", markdown: false).first)
    let oldMessage = UUID()
    let newMessage = UUID()
    let oldDate = Date(timeIntervalSince1970: 0)
    let newDate = Date(timeIntervalSince1970: 1)
    let groups = ReplyMarkdown.groupedLibraryLinks([
      .init(messageID: oldMessage, date: oldDate, link: original),
      .init(messageID: newMessage, date: newDate, link: rawURL),
      .init(messageID: newMessage, date: newDate, link: original),
    ])
    #expect(groups.count == 1)
    let group = try #require(groups.first)
    #expect(group.latest.messageID == newMessage)
    #expect(group.title == "Reader manual")
    #expect(group.sources.map(\.messageID) == [newMessage, oldMessage])

    let thread = UUID()
    let unrelated = "link:\(UUID()):\(original.addressKey)"
    let file = "file:\(UUID())"
    var favorites = Set(["link:\(oldMessage):\(original.addressKey)",
      "link:\(newMessage):\(rawURL.addressKey)", unrelated, file])
    group.migrateFavorites(&favorites, in: thread)
    #expect(favorites == [group.favoriteID(in: thread), unrelated, file])
    group.migrateFavorites(&favorites, in: thread)
    #expect(favorites.count == 3)
    #expect(group.favoriteID(in: thread) != group.favoriteID(in: UUID()))
  }
}

/// The roster shows the last message as a sentence, so its markup must not leak
/// into the sidebar as literal characters.
@MainActor struct ReplyPreviewTests {
  @Test func headingsAndEmphasisLoseTheirMarks() {
    #expect(ReplyMarkdown.preview("## 短答 Rust 是**设计最严谨**的") == "短答 Rust 是设计最严谨的")
    #expect(ReplyMarkdown.preview("### Title") == "Title")
    #expect(ReplyMarkdown.preview("__bold__ and _italic_ and ~~gone~~") == "bold and italic and gone")
  }

  @Test func inlineCodeKeepsItsText() {
    #expect(ReplyMarkdown.preview("run `wc -l` first") == "run wc -l first")
  }

  @Test func listAndQuoteMarksAreDropped() {
    #expect(ReplyMarkdown.preview("- first\n- second") == "first second")
    #expect(ReplyMarkdown.preview("1. one\n2. two") == "one two")
    #expect(ReplyMarkdown.preview("> quoted words") == "quoted words")
  }

  @Test func linksKeepTheirLabel() {
    #expect(
      ReplyMarkdown.preview("see [the docs](https://example.com/a) now") == "see the docs now")
    #expect(
      ReplyMarkdown.preview("![diagram](https://example.com/i.png)") == "diagram")
  }

  @Test func aFenceShowsItsCodeRatherThanItsFences() {
    #expect(ReplyMarkdown.preview("```swift\nlet x = 1\n```") == "let x = 1")
  }

  @Test func escapesBecomeTheirCharacter() {
    #expect(ReplyMarkdown.preview(#"a \*literal\* star"#) == "a *literal* star")
  }

  /// A preview is one line: newlines and runs of spaces collapse.
  @Test func whitespaceCollapsesToOneLine() {
    #expect(ReplyMarkdown.preview("a\n\n  b\t c") == "a b c")
  }

  @Test func longTextIsTruncatedWithAnEllipsis() {
    let long = String(repeating: "word ", count: 100)
    let preview = ReplyMarkdown.preview(long, limit: 20)
    #expect(preview.hasSuffix("…"))
    #expect(preview.count <= 21)
  }

  @Test func plainTextIsUnchanged() {
    #expect(ReplyMarkdown.preview("只是普通的一句话。") == "只是普通的一句话。")
  }
}

/// The roster shows prose, not structure: a code fragment or a table read as a
/// run-on line says nothing a reader can use to tell conversations apart.
@MainActor struct ReplyPreviewStructureTests {
  @Test func aCodeBlockDoesNotBecomeThePreview() {
    let reply = """
      Here is the loader:

      ```rust
      fn load(id: &str) -> Result<Config, Error> {
        let raw = fs::read_to_string(id)?;
        Ok(serde_json::from_str(&raw)?)
      }
      ```

      It propagates errors with `?`.
      """
    let preview = ReplyMarkdown.preview(reply)
    #expect(!preview.contains("fn load"))
    #expect(!preview.contains("serde_json"))
    #expect(preview.contains("Here is the loader"))
  }

  @Test func aTableDoesNotLeakItsDelimiterRow() {
    let reply = """
      2026-11-25（周三）会议清单

      | 时间 | 会议 | 状态 |
      | --- | --- | --- |
      | 10:30-11:00 | 定期沟通 | 已接受 |

      注意两处冲突。
      """
    let preview = ReplyMarkdown.preview(reply)
    #expect(!preview.contains("---"))
    #expect(!preview.contains("|"))
    #expect(preview.contains("会议清单"))
  }

  /// A reply that is nothing but code still needs a preview: an empty roster
  /// line would look like a conversation with no messages.
  @Test func aMessageOfOnlyCodeStillShowsItsCode() {
    let preview = ReplyMarkdown.preview("```swift\nlet x = 1\n```")
    #expect(!preview.isEmpty)
    #expect(preview.contains("let x = 1"))
  }

  @Test func proseSurvivesUntouched() {
    #expect(ReplyMarkdown.preview("就是一句普通的话。") == "就是一句普通的话。")
  }

  /// An empty worker card must not wipe the sidebar: the roster skips empty
  /// visible messages and keeps the previous readable result.
  @Test func threadPreviewSkipsEmptyVisibleMessages() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = ChatThread(title: "T", agent: agent)
    container.mainContext.insert(thread)
    let done = Message(role: .assistant, text: "结果是 42", sequence: 0)
    done.dispatchedTask = "查一下"
    let empty = Message(role: .assistant, text: "", sequence: 1)
    empty.dispatchedTask = "查一下"
    empty.previousWorkerID = done.id
    thread.messages = [done, empty]
    #expect(thread.preview == "结果是 42")
  }

  @Test func threadPreviewFallsBackWhenNothingReadable() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = ChatThread(title: "T", agent: agent)
    container.mainContext.insert(thread)
    let empty = Message(role: .assistant, text: "", sequence: 0)
    thread.messages = [empty]
    #expect(thread.preview == "开始聊天")
  }
}
