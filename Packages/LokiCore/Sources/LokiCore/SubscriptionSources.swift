import Foundation

@MainActor public protocol SubscriptionSourceProbing: AnyObject {
  func probe(_ request: SourceProbeRequest) -> SourceProbeResult
}

@MainActor public protocol GitHubTransport: AnyObject {
  func get(url: URL) -> GitHubHTTPResponse
}

public struct GitHubHTTPResponse: Equatable, Sendable {
  public var status: Int
  public var body: Data
  public var retryAfter: TimeInterval?
  public init(status: Int, body: Data, retryAfter: TimeInterval? = nil) {
    self.status = status
    self.body = body
    self.retryAfter = retryAfter
  }
}

enum SubscriptionNetworkGate {
  /// Tests set this false so a missing stub cannot reach the network.
  nonisolated(unsafe) static var allowNetwork = true
}

@MainActor public final class LocalGitSource: SubscriptionSourceProbing {
  public private(set) var commands: [[String]] = []
  private let gitBinary: String
  public init(gitBinary: String = "/usr/bin/git") { self.gitBinary = gitBinary }

  public func probe(_ request: SourceProbeRequest) -> SourceProbeResult {
    let runner = GitProbe(gitBinary: gitBinary)
    defer { commands = runner.commands }
    return runner.probe(request)
  }

  func probeOffMain(_ request: SourceProbeRequest) async -> SourceProbeResult {
    let binary = gitBinary
    let (result, issued) = await Task.detached(priority: .utility) {
      let runner = GitProbe(gitBinary: binary)
      return (runner.probe(request), runner.commands)
    }.value
    commands = issued
    return result
  }
}

private final class GitProbe {
  let gitBinary: String
  var commands: [[String]] = []
  init(gitBinary: String) { self.gitBinary = gitBinary }
  func probe(_ request: SourceProbeRequest) -> SourceProbeResult {
    guard request.kind == .localGit else {
      return SourceProbeResult(status: .failed, requestCount: 0, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "locator kind mismatch")
    }
    let repo = URL(filePath: request.locator).standardizedFileURL.path
    guard FileManager.default.fileExists(atPath: repo) else {
      return SourceProbeResult(status: .failed, requestCount: 1, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "repository missing")
    }
    do {
      let head = try runGit(repo: repo, arguments: ["rev-parse", "HEAD"])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !head.isEmpty else {
        return SourceProbeResult(status: .failed, requestCount: commands.count,
          cursorToken: request.cursorToken, cursorSequence: request.cursorSequence,
          error: "empty HEAD")
      }
      if !request.baselineEstablished || request.cursorToken.isEmpty {
        return SourceProbeResult(status: .baseline, requestCount: max(commands.count, 1),
          cursorToken: head, cursorSequence: 0)
      }
      if head == request.cursorToken {
        return SourceProbeResult(status: .unchanged, requestCount: max(commands.count, 1),
          cursorToken: head, cursorSequence: request.cursorSequence)
      }
      guard request.cursorToken.allSatisfy(\.isHexDigit) else { throw RuntimeFailure("invalid cursor") }
      let range = request.cursorToken + ".." + head
      let log = try runGit(repo: repo, arguments: [
        "log", "--reverse", "--format=%H%x1f%ct%x1f%s%x1f%b%x1e", range,
      ])
      let events = parseLog(log, after: request.cursorSequence)
      if events.isEmpty {
        return SourceProbeResult(status: .unchanged, requestCount: commands.count,
          cursorToken: head, cursorSequence: request.cursorSequence)
      }
      return SourceProbeResult(status: .changed, requestCount: commands.count,
        cursorToken: head, cursorSequence: request.cursorSequence + events.count, events: events)
    } catch {
      return SourceProbeResult(status: .failed, requestCount: max(commands.count, 1),
        cursorToken: request.cursorToken, cursorSequence: request.cursorSequence,
        error: error.localizedDescription)
    }
  }

  private func runGit(repo: String, arguments: [String]) throws -> String {
    let allowed: Set<String> = ["rev-parse", "log", "show", "diff", "cat-file", "status", "merge-base"]
    guard let verb = arguments.first, allowed.contains(verb) else {
      throw RuntimeFailure("git write or unknown verb blocked")
    }
    commands.append(arguments)
    let process = Process()
    process.executableURL = URL(filePath: gitBinary)
    process.arguments = ["-C", repo] + arguments
    process.environment = [
      "PATH": "/usr/bin:/bin",
      "GIT_TERMINAL_PROMPT": "0",
      "GIT_OPTIONAL_LOCKS": "0",
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_ASKPASS": "/usr/bin/false",
      "GCM_INTERACTIVE": "never",
      "HOME": NSTemporaryDirectory(),
    ]
    let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data().write(to: output, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: output) }
    let file = try FileHandle(forWritingTo: output)
    defer { try? file.close() }
    process.standardOutput = file
    process.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    try process.run()
    if done.wait(timeout: .now() + 15) == .timedOut {
      if process.isRunning { process.terminate() }
      if done.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
        kill(process.processIdentifier, SIGKILL)
      }
      throw RuntimeFailure("git timed out")
    }
    guard try file.offset() < 16 * 1024 * 1024 else { throw RuntimeFailure("git log too large") }
    let data = try Data(contentsOf: output)
    guard process.terminationStatus == 0 else {
      throw RuntimeFailure("git \(verb) failed")
    }
    return String(decoding: data, as: UTF8.self)
  }

  private func parseLog(_ text: String, after offset: Int) -> [RawSourceEvent] {
    text.split(separator: "\u{1e}", omittingEmptySubsequences: true).enumerated().compactMap {
      index, record in
      let parts = record.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
      guard parts.count >= 3 else { return nil }
      let sha = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
      let subject = parts[2]
      let body = parts.count > 3 ? parts[3] : ""
      let sequence = offset + index + 1
      return RawSourceEvent(externalID: sha, sequence: sequence, title: subject,
        untrustedBody: body.isEmpty ? subject : body)
    }
  }
}

@MainActor public final class GitHubReleaseSource: SubscriptionSourceProbing {
  private let transport: any GitHubTransport
  public init(transport: any GitHubTransport = URLSessionGitHubTransport()) {
    self.transport = transport
  }

  public func probe(_ request: SourceProbeRequest) -> SourceProbeResult {
    guard request.kind == .githubReleases else {
      return SourceProbeResult(status: .failed, requestCount: 0, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "locator kind mismatch")
    }
    guard let locator = Self.normalizedLocator(request.locator) else {
      return SourceProbeResult(status: .failed, requestCount: 0, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "invalid github locator")
    }
    guard let url = URL(string: "https://api.github.com/repos/\(locator)/releases?per_page=30") else {
      return SourceProbeResult(status: .failed, requestCount: 0, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "bad url")
    }
    return parse(transport.get(url: url), request)
  }

  var isLive: Bool { transport is URLSessionGitHubTransport }

  func probeLive(_ request: SourceProbeRequest) async -> SourceProbeResult {
    guard let locator = Self.normalizedLocator(request.locator),
      let url = URL(string: "https://api.github.com/repos/\(locator)/releases?per_page=30"),
      SubscriptionNetworkGate.allowNetwork else { return probe(request) }
    var query = URLRequest(url: url, timeoutInterval: 15)
    query.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    query.setValue("Loki-subscription-probe", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await URLSession.shared.data(for: query)
      let http = response as? HTTPURLResponse
      return parse(GitHubHTTPResponse(status: http?.statusCode ?? 0, body: data,
        retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)), request)
    } catch {
      return parse(GitHubHTTPResponse(status: 0, body: Data()), request)
    }
  }

  private func parse(_ response: GitHubHTTPResponse, _ request: SourceProbeRequest) -> SourceProbeResult {
    if response.status == 401 || response.status == 403 {
      return SourceProbeResult(status: .authFailed, requestCount: 1,
        cursorToken: request.cursorToken, cursorSequence: request.cursorSequence,
        error: "HTTP \(response.status)")
    }
    if response.status == 429 {
      return SourceProbeResult(status: .rateLimited, requestCount: 1,
        cursorToken: request.cursorToken, cursorSequence: request.cursorSequence,
        retryAfter: response.retryAfter ?? 60, error: "HTTP 429")
    }
    guard response.status == 200 else {
      return SourceProbeResult(status: .failed, requestCount: 1, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "HTTP \(response.status)")
    }
    let releases = Self.parseReleases(response.body)
    guard let latest = releases.max(by: { $0.sequence < $1.sequence }) else {
      return SourceProbeResult(status: request.baselineEstablished ? .unchanged : .baseline,
        requestCount: 1, cursorToken: request.cursorToken, cursorSequence: request.cursorSequence)
    }
    if !request.baselineEstablished {
      return SourceProbeResult(status: .baseline, requestCount: 1, cursorToken: latest.externalID,
        cursorSequence: latest.sequence)
    }
    let fresh = releases.filter { $0.sequence > request.cursorSequence }
      .sorted { $0.sequence < $1.sequence }
    if fresh.isEmpty {
      return SourceProbeResult(status: .unchanged, requestCount: 1, cursorToken: latest.externalID,
        cursorSequence: max(request.cursorSequence, latest.sequence))
    }
    return SourceProbeResult(status: .changed, requestCount: 1, cursorToken: latest.externalID,
      cursorSequence: latest.sequence, events: fresh)
  }

  public static func normalizedLocator(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#
    return trimmed.range(of: pattern, options: .regularExpression) == nil ? nil : trimmed
  }

  static func parseReleases(_ data: Data) -> [RawSourceEvent] {
    guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      return []
    }
    return array.compactMap { item in
      let idValue = item["id"]
      let id: Int
      if let number = idValue as? Int { id = number }
      else if let number = idValue as? NSNumber { id = number.intValue }
      else { return nil }
      let tag = item["tag_name"] as? String ?? ""
      let name = item["name"] as? String ?? tag
      let body = item["body"] as? String ?? ""
      return RawSourceEvent(externalID: String(id), sequence: id, title: name.isEmpty ? tag : name,
        untrustedBody: body)
    }
  }
}

@MainActor public final class URLSessionGitHubTransport: GitHubTransport {
  public init() {}
  public func get(url: URL) -> GitHubHTTPResponse {
    // Live network requests always use probeLive, never block a synchronous caller.
    GitHubHTTPResponse(status: 0, body: Data("async transport required".utf8))
  }
}

@MainActor public final class SyntheticSource: SubscriptionSourceProbing {
  public struct Snapshot: Equatable, Sendable {
    public var cursorToken: String
    public var cursorSequence: Int
    public var events: [RawSourceEvent]
    public init(cursorToken: String, cursorSequence: Int, events: [RawSourceEvent]) {
      self.cursorToken = cursorToken
      self.cursorSequence = cursorSequence
      self.events = events
    }
  }

  public var snapshots: [String: Snapshot] = [:]
  public var forcedStatus: [String: SourceProbeResult] = [:]
  public private(set) var probeCount = 0
  public init() {}

  public func setSnapshot(locator: String, snapshot: Snapshot) {
    snapshots[locator] = snapshot
  }

  public func probe(_ request: SourceProbeRequest) -> SourceProbeResult {
    probeCount += 1
    if let forced = forcedStatus[request.locator] { return forced }
    guard let snapshot = snapshots[request.locator] else {
      return SourceProbeResult(status: .failed, requestCount: 1, cursorToken: request.cursorToken,
        cursorSequence: request.cursorSequence, error: "synthetic snapshot missing")
    }
    if !request.baselineEstablished {
      return SourceProbeResult(status: .baseline, requestCount: 1,
        cursorToken: snapshot.cursorToken, cursorSequence: snapshot.cursorSequence)
    }
    let fresh = snapshot.events.filter { $0.sequence > request.cursorSequence }
      .sorted { $0.sequence < $1.sequence }
    // Out-of-order older events stay in the snapshot but are filtered by sequence.
    if fresh.isEmpty {
      return SourceProbeResult(status: .unchanged, requestCount: 1,
        cursorToken: snapshot.cursorToken, cursorSequence: snapshot.cursorSequence)
    }
    return SourceProbeResult(status: .changed, requestCount: 1, cursorToken: snapshot.cursorToken,
      cursorSequence: snapshot.cursorSequence, events: fresh)
  }
}

@MainActor public final class SubscriptionSourceCatalog {
  public var git: LocalGitSource
  public var github: GitHubReleaseSource
  public var synthetic: SyntheticSource
  public init(git: LocalGitSource = LocalGitSource(),
    github: GitHubReleaseSource = GitHubReleaseSource(),
    synthetic: SyntheticSource = SyntheticSource()) {
    self.git = git
    self.github = github
    self.synthetic = synthetic
  }

  public func probe(_ request: SourceProbeRequest) -> SourceProbeResult {
    switch request.kind {
    case .localGit: return git.probe(request)
    case .githubReleases: return github.probe(request)
    case .synthetic: return synthetic.probe(request)
    }
  }
}
