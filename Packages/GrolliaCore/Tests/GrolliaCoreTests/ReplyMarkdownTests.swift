import Foundation
import SwiftData
import Testing
@testable import GrolliaCore

@MainActor struct ReplyMarkdownTests {
  @Test func codePayloadIsExactAndFenceBoundariesAreRespected() {
    let payload = "  let x = \"<&|`>\"\r\n\r\n\tprint(x)\r\n"
    #expect(ReplyMarkdown.parse("```swift extra\r\n" + payload + "```\r\n") == [
      .code(language: "swift", text: payload, closed: true)
    ])
    #expect(ReplyMarkdown.parse("```\nx\n````\n") == [.code(language: nil, text: "x\n", closed: true)])
    #expect(ReplyMarkdown.parse("~~~python\nx\n~~~\n") == [.code(language: "python", text: "x\n", closed: true)])
    #expect(ReplyMarkdown.parse("```\n") == [.code(language: nil, text: "", closed: false)])
    #expect(ReplyMarkdown.parse("````sh\n```\nx\n````\nafter") == [
      .code(language: "sh", text: "```\nx\n", closed: true), .paragraph("after")
    ])
    #expect(ReplyMarkdown.parse("```\nx\n```not a close") == [
      .code(language: nil, text: "x\n```not a close", closed: false)
    ])
    let long = String(repeating: "字<& ", count: 10_000)
    #expect(ReplyMarkdown.parse("```text\n" + long) == [.code(language: "text", text: long, closed: false)])
  }

  @Test func fenceDelimitersAndExactCopyWhitespace() {
    #expect(ReplyMarkdown.parse("```\r\n\t  <x>&`\r\n\r\n```\r\n") == [
      .code(language: nil, text: "\t  <x>&`\r\n\r\n", closed: true)
    ])
    #expect(ReplyMarkdown.parse("~~~~python extra\n```\n  print(1)\n~~~~~") == [
      .code(language: "python", text: "```\n  print(1)\n", closed: true)
    ])
    #expect(ReplyMarkdown.parse("````swift\n```\ntext\n````") == [
      .code(language: "swift", text: "```\ntext\n", closed: true)
    ])
    #expect(ReplyMarkdown.parse("```\n```") == [.code(language: nil, text: "", closed: true)])
  }

  @Test func nestedMixedListsAndParagraphBoundaries() throws {
    let parsed = ReplyMarkdown.parse("# Title\n\nintro **bold**\nnext line\n\n1. first\n   - nested\n     continuation\n   + other\n2) second\n\nafter\n> quote\n> next")
    #expect(parsed.count == 5)
    #expect(parsed[0] == .heading(level: 1, text: "Title"))
    #expect(parsed[1] == .paragraph("intro **bold**\nnext line"))
    guard case .list(let items) = parsed[2] else { Issue.record("Missing list"); return }
    #expect(items.map(\.marker) == ["1.", "-", "+", "2)"])
    #expect(items.map(\.indent) == [0, 3, 3, 0])
    #expect(items[1].text == "nested\ncontinuation")
    #expect(parsed[3] == .paragraph("after"))
    #expect(parsed[4] == .quote("quote\nnext"))
    #expect(ReplyMarkdown.parse("-not a list\n1234567890. too long") == [.paragraph("-not a list\n1234567890. too long")])
  }

  @Test func tablesAlignPreserveEscapesAndRejectMalformedRows() {
    let parsed = ReplyMarkdown.parse("| Left | Middle | Right |\n| :--- | :---: | ---: |\n| a\\|b | `x|y` | end |\n|short|row|\nafter")
    #expect(parsed == [
      .table(headers: ["Left", "Middle", "Right"], alignment: [.left, .center, .right],
        rows: [["a\\|b", "`x|y`", "end"]]),
      .paragraph("|short|row|\nafter")
    ])
    #expect(ReplyMarkdown.parse("| H |\n| --- |") == [.table(headers: ["H"], alignment: [.left], rows: [])])
    #expect(ReplyMarkdown.parse("| |\n| --- |\n| |") == [.table(headers: [""], alignment: [.left], rows: [[""]])])
    for malformed in ["| A | B |\n| --- |", "| A |\n| -- |", "|\n|", "A | B\nwords | words"] {
      #expect(ReplyMarkdown.parse(malformed) == [.paragraph(malformed)])
    }
    #expect(ReplyMarkdown.parse("A | B\n--- | ---\nx | ``a|`b``") == [
      .table(headers: ["A", "B"], alignment: [.left, .left], rows: [["x", "``a|`b``"]])
    ])
  }

  @Test func unsafeMarkupIsLiteralAndLinksAreRestricted() throws {
    for text in ["<script>alert(1)</script>", "<img src=x onerror=alert(1)>", "hello <b>world</b>"] {
      let rendered = ReplyMarkdown.inline(text)
      #expect(String(rendered.characters) == text)
      #expect(rendered.runs.allSatisfy { $0.link == nil })
    }
    for target in ["javascript:alert", "file:///etc/passwd", "data:text/html,hello", "grollia://action", "/relative"] {
      let inline = ReplyMarkdown.inline("[link](\(target))")
      #expect(inline.runs.allSatisfy { $0.link == nil })
      #expect(!ReplyMarkdown.isAllowedLink(try #require(URL(string: target))))
    }
    let inline = ReplyMarkdown.inline("**bold** and *emphasis* and `code` [site](https://example.com)")
    #expect(String(inline.characters) == "bold and emphasis and code site")
    #expect(inline.runs.contains { $0.link?.absoluteString == "https://example.com" })
    #expect(inline.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
  }

  @Test func streamedReplyAndReopenPreserveRawMarkdownAndCodeCopyPayload() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "reply.store")
    let source = "## Answer\n\n```swift\n  print(\"hello\")\n```\n\n| A | B |\n| --- | ---: |\n| x | 2 |"
    try persist(source, at: url)
    let container = try Persistence.makeContainer(at: url)
    let reply = try #require(container.mainContext.fetch(FetchDescriptor<Message>()).last)
    #expect(reply.text == source)
    #expect(ReplyMarkdown.parse(reply.text) == ReplyMarkdown.parse(source))
    guard case .code(_, let copyPayload, true) = ReplyMarkdown.parse(reply.text)[1] else {
      Issue.record("Missing persisted code"); return
    }
    #expect(copyPayload == "  print(\"hello\")\n")
  }
  private func persist(_ source: String, at url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    let reply = Message(role: .assistant, text: "", sequence: 0)
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    let boundary = source.index(source.startIndex, offsetBy: source.count / 2)
    for fragment in [String(source[..<boundary]), String(source[boundary...])] {
      store.apply(.text(fragment), reply: reply, thread: thread)
    }
    store.apply(.done, reply: reply, thread: thread)
    #expect(store.save())
  }
}
