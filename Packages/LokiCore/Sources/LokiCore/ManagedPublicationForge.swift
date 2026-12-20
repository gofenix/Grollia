import Foundation
import Synchronization

public protocol ManagedPublicationForge: Sendable {
  func push(_ request: ManagedPublicationPushRequest) async throws -> ManagedPublicationPushReceipt
  func createPullRequest(_ request: ManagedPublicationPRRequest) async throws -> ManagedPublicationPRReceipt
  func lookupBranchCommit(repository: String, branch: String) async throws -> ManagedPublicationLookup<String>
  func lookupPullRequest(
    repository: String, head: String, base: String
  ) async throws -> ManagedPublicationLookup<ManagedPublicationPRReceipt>
  func lookupCI(repository: String, pullRequest: String) async throws -> ManagedPublicationLookup<ManagedPublicationCIState>
}

public struct ManagedPublicationSimulatedCrash: Error, Equatable, Sendable {
  public var message: String
  public init(_ message: String) { self.message = message }
}

/// In-memory / file-backed forge. Tests use this and never touch GitHub.
public final class ManagedPublicationFakeForge: ManagedPublicationForge, @unchecked Sendable {
  public struct State: Codable, Equatable, Sendable {
    public var branches: [String: String]
    public var pullRequests: [ManagedPublicationPRReceipt]
    public var pushRequests: Int
    public var pullRequestRequests: Int
    public var crashAfterPush: Bool
    public var crashAfterPullRequest: Bool
    public var lookupFails: Bool
    public var ci: [String: ManagedPublicationCIState]
    public init(
      branches: [String: String] = [:], pullRequests: [ManagedPublicationPRReceipt] = [],
      pushRequests: Int = 0, pullRequestRequests: Int = 0, crashAfterPush: Bool = false,
      crashAfterPullRequest: Bool = false, lookupFails: Bool = false,
      ci: [String: ManagedPublicationCIState] = [:]
    ) {
      self.branches = branches
      self.pullRequests = pullRequests
      self.pushRequests = pushRequests
      self.pullRequestRequests = pullRequestRequests
      self.crashAfterPush = crashAfterPush
      self.crashAfterPullRequest = crashAfterPullRequest
      self.lookupFails = lookupFails
      self.ci = ci
    }
  }

  private let stateURL: URL?
  private let box: Mutex<State>

  public init(stateURL: URL? = nil, state: State = State()) {
    self.stateURL = stateURL
    let loaded: State
    if let stateURL, let data = try? Data(contentsOf: stateURL),
      let decoded = try? ManagedPublicationJSON.decoder.decode(State.self, from: data)
    {
      loaded = decoded
    } else {
      loaded = state
    }
    self.box = Mutex(loaded)
  }

  public var snapshot: State { box.withLock { $0 } }

  public func update(_ mutate: (inout State) -> Void) {
    box.withLock { state in
      mutate(&state)
      persist(state)
    }
  }

  @MainActor var afterPush: (@MainActor @Sendable () -> Void)?

  public func push(_ request: ManagedPublicationPushRequest) async throws -> ManagedPublicationPushReceipt {
    let receipt = try recordPush(request)
    await afterPush?()
    return receipt
  }

  public func createPullRequest(_ request: ManagedPublicationPRRequest) async throws -> ManagedPublicationPRReceipt {
    try recordPullRequest(request)
  }

  public func lookupBranchCommit(repository: String, branch: String) async throws -> ManagedPublicationLookup<String> {
    box.withLock { state in
      if state.lookupFails { return .unknown("branch lookup failed") }
      if let commit = state.branches[branchKey(repository, branch)] { return .found(commit) }
      return .notFound
    }
  }

  public func lookupPullRequest(
    repository: String, head: String, base: String
  ) async throws -> ManagedPublicationLookup<ManagedPublicationPRReceipt> {
    box.withLock { state in
      if state.lookupFails { return .unknown("pull request lookup failed") }
      if let receipt = state.pullRequests.first(where: { $0.headBranch == head && $0.baseBranch == base }) {
        return .found(receipt)
      }
      return .notFound
    }
  }

  public func lookupCI(
    repository: String, pullRequest: String
  ) async throws -> ManagedPublicationLookup<ManagedPublicationCIState> {
    box.withLock { state in
      if state.lookupFails { return .unknown("CI lookup failed") }
      if let value = state.ci[pullRequest] { return .found(value) }
      return .found(.pending)
    }
  }

  private func recordPush(_ request: ManagedPublicationPushRequest) throws -> ManagedPublicationPushReceipt {
    try box.withLock { state in
      state.pushRequests += 1
      state.branches[branchKey(request.repository, request.headBranch)] = request.commitSHA
      persist(state)
      if state.crashAfterPush {
        throw ManagedPublicationSimulatedCrash("crashed after push before receipt")
      }
      return ManagedPublicationPushReceipt(commitSHA: request.commitSHA, branch: request.headBranch)
    }
  }

  private func recordPullRequest(_ request: ManagedPublicationPRRequest) throws -> ManagedPublicationPRReceipt {
    try box.withLock { state in
      state.pullRequestRequests += 1
      let receipt = ManagedPublicationPRReceipt(
        id: "pr-\(state.pullRequestRequests)", url: "fake://pr/\(state.pullRequestRequests)",
        headBranch: request.headBranch, baseBranch: request.baseBranch, commitSHA: request.commitSHA)
      if let existing = state.pullRequests.first(where: {
        $0.headBranch == request.headBranch && $0.baseBranch == request.baseBranch
      }) {
        persist(state)
        if state.crashAfterPullRequest {
          throw ManagedPublicationSimulatedCrash("crashed after pull request before receipt")
        }
        return existing
      }
      state.pullRequests.append(receipt)
      persist(state)
      if state.crashAfterPullRequest {
        throw ManagedPublicationSimulatedCrash("crashed after pull request before receipt")
      }
      return receipt
    }
  }

  private func branchKey(_ repository: String, _ branch: String) -> String { "\(repository)|\(branch)" }

  private func persist(_ state: State) {
    guard let stateURL else { return }
    if let data = try? ManagedPublicationJSON.encoder.encode(state) {
      try? data.write(to: stateURL, options: .atomic)
    }
  }
}

/// Live git/gh implementation. Tests must not call write methods.
public struct ManagedPublicationLiveForge: ManagedPublicationForge, Sendable {
  public var gitBinary: String
  public var ghBinary: String
  public var allowExternalWrites: Bool

  public init(gitBinary: String = "/usr/bin/git", ghBinary: String = "/opt/homebrew/bin/gh", allowExternalWrites: Bool = false) {
    self.gitBinary = gitBinary
    self.ghBinary = ghBinary
    self.allowExternalWrites = allowExternalWrites
  }

  static func githubName(_ url: String) throws -> String {
    for prefix in ["https://github.com/", "git@github.com:", "ssh://git@github.com/"] where url.hasPrefix(prefix) {
      var name = String(url.dropFirst(prefix.count))
      if name.hasSuffix(".git") { name.removeLast(4) }
      if name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]*/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil,
        !name.contains(".."), !name.hasSuffix("/.") { return name }
    }
    throw ManagedPublicationError.unauthorized("Expected exactly one GitHub repository.")
  }

  func githubRepository(_ directory: String) throws -> String {
    func remote(_ options: [String]) throws -> String {
      let url = try ManagedPublicationGit.run(["remote", "get-url", "--all"] + options + ["origin"],
        directory: directory, gitBinary: gitBinary, environment: ProcessInfo.processInfo.environment)
      return try Self.githubName(url.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let source = try remote([])
    guard try remote(["--push"]) == source else {
      throw ManagedPublicationError.unauthorized("Push target differs from origin.")
    }
    return source
  }

  public func pushArguments(_ request: ManagedPublicationPushRequest) -> [String] {
    ["push", "origin", "\(request.commitSHA):refs/heads/\(request.headBranch)"]
  }

  public func createPullRequestArguments(_ request: ManagedPublicationPRRequest) -> [String] {
    [
      "pr", "create", "--repo", request.repository, "--head", request.headBranch, "--base", request.baseBranch,
      "--title", request.title, "--body", request.body,
    ]
  }

  public func lookupBranchArguments(branch: String) -> [String] {
    ["ls-remote", "origin", "refs/heads/\(branch)"]
  }

  public func lookupPullRequestArguments(repository: String, head: String, base: String) -> [String] {
    ["pr", "list", "--state", "all", "--repo", repository, "--head", head, "--base", base, "--json", "number,url,headRefName,baseRefName,headRefOid"]
  }

  public func lookupCIArguments(repository: String, pullRequest: String) -> [String] {
    ["pr", "checks", pullRequest, "--repo", repository, "--json", "bucket"]
  }

  public func push(_ request: ManagedPublicationPushRequest) async throws -> ManagedPublicationPushReceipt {
    try refuseUnlessAllowed()
    guard try githubRepository(request.worktreePath) == githubRepository(request.repository) else {
      throw ManagedPublicationError.unauthorized("Worktree points to a different repository.")
    }
    let result = try ManagedPublicationCommand.capture(
      binary: gitBinary, arguments: pushArguments(request), directory: request.worktreePath,
      environment: ProcessInfo.processInfo.environment, timeout: 60)
    guard result.status == 0 else {
      throw ManagedPublicationError.unknownExternalResult("git push failed")
    }
    return ManagedPublicationPushReceipt(commitSHA: request.commitSHA, branch: request.headBranch)
  }

  public func createPullRequest(_ request: ManagedPublicationPRRequest) async throws -> ManagedPublicationPRReceipt {
    try refuseUnlessAllowed()
    var request = request
    request.repository = try githubRepository(request.repository)
    let result = try ManagedPublicationCommand.capture(
      binary: ghBinary, arguments: createPullRequestArguments(request), directory: request.worktreePathFallback,
      environment: ProcessInfo.processInfo.environment, timeout: 60)
    guard result.status == 0 else {
      throw ManagedPublicationError.unknownExternalResult("gh pr create failed")
    }
    let url = String(data: result.output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard url.hasPrefix("https://github.com/\(request.repository)/pull/"), Int(url.split(separator: "/").last ?? "") != nil else {
      throw ManagedPublicationError.unknownExternalResult("Invalid pull request receipt.")
    }
    return ManagedPublicationPRReceipt(
      id: url, url: url, headBranch: request.headBranch, baseBranch: request.baseBranch, commitSHA: request.commitSHA)
  }

  public func lookupBranchCommit(repository: String, branch: String) async throws -> ManagedPublicationLookup<String> {
    do {
      let result = try ManagedPublicationCommand.capture(
        binary: gitBinary, arguments: lookupBranchArguments(branch: branch), directory: repository,
        environment: ProcessInfo.processInfo.environment, timeout: 30)
      guard result.status == 0 else { return .unknown("git ls-remote failed") }
      let text = String(data: result.output, encoding: .utf8) ?? ""
      let sha = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
      return sha.isEmpty ? .notFound : .found(sha)
    } catch {
      return .unknown(error.localizedDescription)
    }
  }

  public func lookupPullRequest(
    repository: String, head: String, base: String
  ) async throws -> ManagedPublicationLookup<ManagedPublicationPRReceipt> {
    do {
      let result = try ManagedPublicationCommand.capture(
        binary: ghBinary, arguments: lookupPullRequestArguments(repository: try githubRepository(repository), head: head, base: base),
        directory: FileManager.default.temporaryDirectory.path,
        environment: ProcessInfo.processInfo.environment, timeout: 30)
      guard result.status == 0 else { return .unknown("gh pr list failed") }
      guard let rows = try JSONSerialization.jsonObject(with: result.output) as? [[String: Any]] else {
        return .unknown("gh pr list returned invalid JSON")
      }
      guard let row = rows.first else { return .notFound }
      guard rows.count == 1, row["headRefName"] as? String == head, row["baseRefName"] as? String == base else {
        return .unknown("Ambiguous pull request.")
      }
      let number = row["number"].map { "\($0)" } ?? ""
      let url = row["url"] as? String ?? ""
      let commit = row["headRefOid"] as? String ?? ""
      return .found(
        ManagedPublicationPRReceipt(id: number, url: url, headBranch: head, baseBranch: base, commitSHA: commit))
    } catch {
      return .unknown(error.localizedDescription)
    }
  }

  public func lookupCI(
    repository: String, pullRequest: String
  ) async throws -> ManagedPublicationLookup<ManagedPublicationCIState> {
    do {
      let result = try ManagedPublicationCommand.capture(
        binary: ghBinary, arguments: lookupCIArguments(repository: try githubRepository(repository), pullRequest: pullRequest),
        directory: FileManager.default.temporaryDirectory.path,
        environment: ProcessInfo.processInfo.environment, timeout: 30)
      guard [0, 1, 8].contains(result.status),
        let checks = try? JSONSerialization.jsonObject(with: result.output) as? [[String: Any]],
        !checks.isEmpty else { return .unknown("gh pr checks unavailable") }
      let buckets = checks.map { $0["bucket"] as? String ?? "" }
      if buckets.contains("fail") || buckets.contains("cancel") { return .found(.failure) }
      if buckets.contains("pending") { return .found(.pending) }
      guard result.status == 0, buckets.allSatisfy({ ["pass", "skipping"].contains($0) }) else {
        return .unknown("Unrecognized CI outcome")
      }
      return .found(.success)
    } catch {
      return .unknown(error.localizedDescription)
    }
  }

  private func refuseUnlessAllowed() throws {
    guard allowExternalWrites else {
      throw ManagedPublicationError.unauthorized("Live forge writes are disabled.")
    }
  }
}

extension ManagedPublicationPRRequest {
  fileprivate var worktreePathFallback: String { FileManager.default.temporaryDirectory.path }
}
