import AppKit
import LokiCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct ArtifactPreview: View {
  let item: ConversationArtifact
  let directory: URL
  @Environment(\.dismiss) private var dismiss
  @State private var issue: String?
  @State private var loading = true

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        FeatureGlyph(symbol: item.kind.symbol, color: item.kind.iconColor, size: 36)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.title).font(Theme.Typography.h3).lineLimit(1)
          Text(item.kind == .app ? "离线网页应用" : "离线页面")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        Spacer()
        Button("导出…", systemImage: "square.and.arrow.up", action: export)
          .buttonStyle(QuietChipStyle())
        Button("完成") { dismiss() }.buttonStyle(PrimaryButtonStyle(compact: true))
          .keyboardShortcut(.cancelAction)
      }
      .padding(14)
      Divider()
      if let issue {
        ContentUnavailableView("无法预览", systemImage: "doc.badge.ellipsis",
          description: Text(issue))
      } else {
        ArtifactWebView(directory: directory, allowsScripts: item.kind == .app,
          finished: { loading = false }, failed: { issue = $0 })
          .overlay {
            if loading {
              VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在准备预览…").font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary)
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .background(Theme.Palette.canvas)
              .transition(.opacity)
              .accessibilityElement(children: .combine)
            }
          }
          .gAnimation(Theme.Motion.ease(0.18), value: loading)
      }
    }
    .frame(minWidth: 530, idealWidth: 760, minHeight: 410, idealHeight: 560)
  }

  private func export() {
    let panel = NSSavePanel()
    panel.title = "导出 \(item.title)"
    panel.nameFieldStringValue = item.title
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try FileManager.default.copyItem(at: directory, to: url)
    } catch {
      let alert = NSAlert(error: error)
      alert.runModal()
    }
  }
}

private struct ArtifactWebView: NSViewRepresentable {
  let directory: URL
  let allowsScripts: Bool
  let finished: () -> Void
  let failed: (String) -> Void

  func makeCoordinator() -> ArtifactBrowser {
    ArtifactBrowser(directory: directory, allowsScripts: allowsScripts, finished: finished, failed: failed)
  }

  func makeNSView(context: Context) -> WKWebView {
    let browser = context.coordinator
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsScripts
    configuration.setURLSchemeHandler(browser, forURLScheme: ArtifactBrowser.scheme)
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.navigationDelegate = browser
    browser.load(in: view)
    return view
  }

  func updateNSView(_ view: WKWebView, context: Context) {}
}

@MainActor private final class ArtifactBrowser: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
  static let scheme = "grollia-artifact"
  private let directory: URL
  private let policy: String
  private let finished: () -> Void
  private let failed: (String) -> Void

  init(directory: URL, allowsScripts: Bool, finished: @escaping () -> Void,
    failed: @escaping (String) -> Void) {
    self.directory = directory.resolvingSymlinksInPath()
    self.finished = finished
    self.failed = failed
    let scripts = allowsScripts ? "\(Self.scheme): 'unsafe-inline'" : "'none'"
    policy = "default-src 'none'; script-src \(scripts); style-src \(Self.scheme): 'unsafe-inline'; "
      + "img-src \(Self.scheme): data:; font-src \(Self.scheme):; media-src \(Self.scheme):; "
      + "connect-src \(Self.scheme):; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
  }

  func load(in view: WKWebView) {
    Task { @MainActor [weak view] in
      do {
        guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
          forIdentifier: "GrolliaArtifactOffline", encodedContentRuleList: """
          [{"trigger":{"url-filter":"^http"},"action":{"type":"block"}},
           {"trigger":{"url-filter":"^ws"},"action":{"type":"block"}},
           {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
           {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}]
          """)
        else { throw URLError(.cannotLoadFromNetwork) }
        guard let view else { return }
        view.configuration.userContentController.add(rules)
        let url = URL(string: "\(Self.scheme)://preview/index.html")!
        view.load(URLRequest(url: url))
      } catch {
        if view != nil { failed(error.localizedDescription) }
      }
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    guard action.targetFrame?.isMainFrame == true, let url = action.request.url,
      url.scheme == Self.scheme, url.host == "preview", !action.shouldPerformDownload
    else { return .cancel }
    return .allow
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    finished()
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
    if (error as NSError).code != NSURLErrorCancelled { failed(error.localizedDescription) }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    failed("预览进程已停止。")
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: any Error
  ) {
    if (error as NSError).code != NSURLErrorCancelled { failed(error.localizedDescription) }
  }

  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    do {
      guard let url = task.request.url, url.host == "preview", task.request.httpMethod == "GET"
      else { throw URLError(.unsupportedURL) }
      let parts = url.path.split(separator: "/")
      guard !parts.isEmpty, parts.allSatisfy({ !$0.hasPrefix(".") })
      else { throw URLError(.fileDoesNotExist) }
      let file = parts.reduce(directory) { $0.appending(path: String($1)) }.resolvingSymlinksInPath()
      guard file.path.hasPrefix(directory.path + "/"),
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024
      else { throw URLError(.fileDoesNotExist) }

      var data = try Data(contentsOf: file, options: .mappedIfSafe)
      var mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
        ?? "application/octet-stream"
      if mime == "text/html" {
        guard let body = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        data = Data("<!doctype html><meta charset=utf-8><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">\(body)".utf8)
        mime = "text/html; charset=utf-8"
      }
      guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Type": mime, "Content-Security-Policy": policy,
          "Access-Control-Allow-Origin": "*", "X-Content-Type-Options": "nosniff"])
      else { throw URLError(.badServerResponse) }
      task.didReceive(response)
      task.didReceive(data)
      task.didFinish()
    } catch { task.didFailWithError(error) }
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
