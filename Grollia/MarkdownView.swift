import AppKit
import GrolliaCore
import SwiftUI

/// Native, read-only reply presentation. No web view or HTML execution.
struct MarkdownView: View {
  let source: String
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(Array(ReplyMarkdown.parse(source).enumerated()), id: \.offset) { _, block in
        switch block {
        case .paragraph(let text): inline(text)
        case .heading(let level, let text):
          inline(text).font(.system(size: level <= 2 ? 23 : 16, weight: .semibold)).padding(.top, 4)
        case .quote(let text):
          inline(text).foregroundStyle(.secondary).padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        case .code(let language, let text, let closed):
          ReplyCodeView(language: language, code: text, closed: closed)
        case .list(let items):
          VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
              HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(["-", "+", "*"].contains(item.marker) ? "•" : item.marker)
                  .monospacedDigit().frame(minWidth: 20, alignment: .trailing)
                inline(item.text).frame(maxWidth: .infinity, alignment: .leading)
              }.padding(.leading, CGFloat(min(item.indent, 24)) * 7)
            }
          }
        case .table(let headers, let alignment, let rows):
          ReplyTableView(headers: headers, alignment: alignment, rows: rows)
        }
      }
    }
    .font(.system(size: 14)).lineSpacing(5).textSelection(.enabled)
    .environment(\.openURL, OpenURLAction { url in
      ReplyMarkdown.isAllowedLink(url) ? .systemAction : .discarded
    })
  }
  private func inline(_ text: String) -> Text { Text(ReplyMarkdown.inline(text)) }
}

private struct ReplyCodeView: View {
  let language: String?
  let code: String
  let closed: Bool
  @State private var copyStatus: String?
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(language ?? "Code").font(.caption.monospaced()).lineLimit(1)
        if !closed { Text("Unclosed fence").font(.caption).foregroundStyle(.secondary) }
        Spacer()
        Button(copyStatus ?? "Copy") {
          let board = NSPasteboard.general
          board.clearContents()
          copyStatus = board.setString(code, forType: .string) ? "Copied" : "Copy failed"
        }.accessibilityLabel("Copy code").help("Copy exact code text")
      }.padding(10)
      Divider()
      ScrollView(.horizontal) {
        Text(verbatim: code).font(.system(size: 12, design: .monospaced))
          .fixedSize(horizontal: true, vertical: false).textSelection(.enabled).padding(12)
      }
    }
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    .onChange(of: code) { _, _ in copyStatus = nil }
  }
}

private struct ReplyTableView: View {
  let headers: [String]
  let alignment: [ReplyAlignment]
  let rows: [[String]]
  private func columnAlignment(_ index: Int) -> Alignment {
    switch alignment[index] {
    case .left: .leading
    case .center: .center
    case .right: .trailing
    }
  }
  var body: some View {
    ScrollView(.horizontal) {
      Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
        GridRow {
          ForEach(headers.indices, id: \.self) { index in
            cell(headers[index], index: index).fontWeight(.semibold)
              .background(.quaternary.opacity(0.5))
          }
        }
        ForEach(rows.indices, id: \.self) { row in
          GridRow {
            ForEach(headers.indices, id: \.self) { index in cell(rows[row][index], index: index) }
          }
        }
      }
    }
    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
  }
  private func cell(_ text: String, index: Int) -> some View {
    Text(ReplyMarkdown.inline(text)).textSelection(.enabled)
      .multilineTextAlignment(alignment[index] == .right ? .trailing : alignment[index] == .center ? .center : .leading)
      .frame(width: 190, alignment: columnAlignment(index)).fixedSize(horizontal: false, vertical: true)
      .padding(10).overlay(Rectangle().stroke(.quaternary, lineWidth: 0.5))
  }
}
