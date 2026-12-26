import Foundation
import Testing

@testable import LokiCore

/// Tables are lifted out of a reply so they can be drawn as real text. These
/// tests pin the shapes a model actually emits, including the ones that used to
/// be read as a table when they were not.
@MainActor struct ReplySegmentsTests {
  @Test func standaloneImagesSeparateProseAndTables() {
    let source = """
      Before.
        ![alt](/tmp/a.png)
      | A | B |
      | - | - |
      | x | y |
      ![shot](<file:///tmp/my shot.png>)
      ![](/tmp/a(1).png)
      After.
      """
    #expect(ReplySegments.split(source) == [
      .markdown("Before."),
      .localImage(alt: "alt", destination: "/tmp/a.png"),
      .table(.init(headers: ["A", "B"], alignments: [.leading, .leading], rows: [["x", "y"]])),
      .localImage(alt: "shot", destination: "file:///tmp/my shot.png"),
      .localImage(alt: "", destination: "/tmp/a(1).png"),
      .markdown("After."),
    ])
  }

  @Test func fencedInlineAndRemoteImagesStayMarkdown() {
    let source = """
      ```swift
      ~~~
      ![example](/tmp/a.png)
      ```
      ~~~~
      ```
      ~~~
      ![example](file:///tmp/b.png)
      | A | B |
      | - | - |
      ~~~~
      ![remote](https://example.org/image.png)
      Inline ![example](/tmp/c.png)
      ![a](/tmp/a.png) ![b](/tmp/b.png)
      """
    #expect(ReplySegments.split(source + "\n![](/tmp/end.png)") == [
      .markdown(source), .localImage(alt: "", destination: "/tmp/end.png"),
    ])
  }

  @Test func aTableBetweenParagraphsBecomesItsOwnSegment() {
    let source = """
      Before.

      | Time | Meeting |
      | --- | --- |
      | 10:30 | Standup |
      | 11:00 | Review |

      After.
      """
    let segments = ReplySegments.split(source)
    #expect(segments.count == 3)
    guard case .markdown(let first) = segments[0] else {
      Issue.record("expected leading prose")
      return
    }
    #expect(first == "Before.")
    guard case .table(let table) = segments[1] else {
      Issue.record("expected a table")
      return
    }
    #expect(table.headers == ["Time", "Meeting"])
    #expect(table.rows == [["10:30", "Standup"], ["11:00", "Review"]])
    guard case .markdown(let last) = segments[2] else {
      Issue.record("expected trailing prose")
      return
    }
    #expect(last == "After.")
  }

  @Test func outerPipesAreOptional() {
    let table = ReplySegments.split("a | b\n--- | ---\n1 | 2")
    guard case .table(let parsed) = table.first else {
      Issue.record("expected a table")
      return
    }
    #expect(parsed.headers == ["a", "b"])
    #expect(parsed.rows == [["1", "2"]])
  }

  @Test func alignmentMarkersAreRead() {
    let segments = ReplySegments.split("| a | b | c |\n| :-- | :-: | --: |\n| 1 | 2 | 3 |")
    guard case .table(let table) = segments.first else {
      Issue.record("expected a table")
      return
    }
    #expect(table.alignments == [.leading, .center, .trailing])
  }

  /// A paragraph with a pipe in it is prose, not a table.
  @Test func proseWithAPipeIsNotATable() {
    let segments = ReplySegments.split("use `a | b` to pipe output")
    #expect(segments.count == 1)
    guard case .markdown = segments[0] else {
      Issue.record("expected prose")
      return
    }
  }

  /// A delimiter row that does not have one marker per column is not a table.
  @Test func aMismatchedDelimiterIsNotATable() {
    let segments = ReplySegments.split("| a | b |\n| --- |\n| 1 | 2 |")
    guard case .markdown(let text) = segments[0] else {
      Issue.record("expected prose")
      return
    }
    #expect(text.contains("| a | b |"))
  }

  @Test func aTableInsideAFenceStaysCode() {
    let source = """
      ```markdown
      | a | b |
      | --- | --- |
      | 1 | 2 |
      ```
      """
    let segments = ReplySegments.split(source)
    #expect(segments.count == 1)
    guard case .markdown = segments[0] else {
      Issue.record("expected code")
      return
    }
  }

  @Test func raggedRowsArePaddedAndClippedToTheHeader() {
    let segments = ReplySegments.split("| a | b |\n| --- | --- |\n| 1 |\n| 1 | 2 | 3 |")
    guard case .table(let table) = segments.first else {
      Issue.record("expected a table")
      return
    }
    #expect(table.rows == [["1", ""], ["1", "2"]])
  }

  @Test func escapedPipesStayInsideTheirCell() {
    #expect(ReplySegments.cells(#"| a \| b | c |"#) == ["a | b", "c"])
  }

  @Test func aReplyWithNoTableIsOneSegment() {
    let segments = ReplySegments.split("# Title\n\nSome words.")
    #expect(segments.count == 1)
  }
}
