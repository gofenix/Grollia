import Darwin
import Foundation

struct ManagedPublicationPatchArtifact: Sendable {
  var worktreePath: String
  var patchPath: String
  var patchHash: String
  var changedPaths: [String]
  var generatorPID: Int32
}

enum ManagedPublicationIsolation {
  static let credentialKeys = [
    "GITHUB_TOKEN", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_PAT", "GH_PAT",
    "SSH_AUTH_SOCK", "GIT_ASKPASS", "SSH_ASKPASS", "GIT_CONFIG_PARAMETERS",
  ]

  static func sanitizedEnvironment(home: String, scratch: String) -> [String: String] {
    [
      "PATH": "/usr/bin:/bin:/opt/homebrew/bin",
      "HOME": home,
      "TMPDIR": scratch.hasSuffix("/") ? scratch : scratch + "/",
      "LANG": "C",
      "LC_ALL": "C",
      "GIT_TERMINAL_PROMPT": "0",
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_CONFIG_SYSTEM": "/dev/null",
    ]
  }

  static func containsCredentials(_ environment: [String: String]) -> Bool {
    credentialKeys.contains { key in
      guard let value = environment[key] else { return false }
      return !value.isEmpty
    }
  }

  static func resolveGitBinary() -> String {
    if let found = try? ManagedPublicationCommand.capture(
      binary: "/usr/bin/xcrun", arguments: ["--find", "git"], directory: "/",
      environment: ["PATH": "/usr/bin:/bin"], timeout: 5),
      found.status == 0,
      let path = String(data: found.output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      FileManager.default.isExecutableFile(atPath: path)
    {
      return path
    }
    return "/usr/bin/git"
  }

  static func resolvePythonBinary() -> String? {
    ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
      .first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  static func resolved(_ path: String) -> String {
    if let pointer = realpath(path, nil) {
      defer { free(pointer) }
      return String(cString: pointer)
    }
    var value = URL(fileURLWithPath: path).standardizedFileURL.path
    if value.hasPrefix("/var/") || value.hasPrefix("/tmp/") { value = "/private" + value }
    return value
  }

  static func sandboxProfile(binary: String, writable: [String], readable: [String] = []) -> String {
    let executable = URL(fileURLWithPath: resolved(binary))
    let bin = executable.deletingLastPathComponent()
    let runtime = bin.deletingLastPathComponent()
    let python = executable.lastPathComponent.hasPrefix("python")
    let helper = runtime.appending(path: "Resources/Python.app/Contents/MacOS/Python")
    let executables = [binary, executable.path] + (python ? [helper.path] : [])
    let libraries = python ? [runtime.path, "/opt/homebrew/Cellar", "/opt/homebrew/opt"] : []
    let writes = writable.map { "(subpath \"\(escape(resolved($0)))\")" }.joined(separator: " ")
    let reads = (readable + libraries).map { "(subpath \"\(escape(resolved($0)))\")" }.joined(separator: " ")
    let programs = executables.map { "(literal \"\(escape($0))\")" }.joined(separator: " ")
    return """
      (version 1)
      (deny default)
      (allow process-exec \(programs))
      (allow sysctl-read)
      (allow mach-lookup)
      (allow file-read-metadata)
      (allow file-read* (literal "/") (subpath "/usr/lib") (subpath "/System")
        (literal "/private/etc/localtime") (literal "/dev/null") (literal "/dev/urandom")
        \(programs) \(reads) \(writes))
      (allow file-write* \(writes) (literal "/dev/null") (literal "/dev/dtracehelper") (subpath "/dev/fd"))
      (deny network*)
      """
  }

  private static func escape(_ path: String) -> String {
    path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
  }

  static let generatorScript = #"""
    import json, os, sys
    from pathlib import Path

    FORBIDDEN = [
      "GITHUB_TOKEN", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_PAT", "GH_PAT",
      "SSH_AUTH_SOCK", "GIT_ASKPASS", "SSH_ASKPASS",
    ]
    present = [key for key in FORBIDDEN if os.environ.get(key)]
    if present:
        sys.stderr.write("refusing to generate a patch with write credentials\n")
        sys.exit(3)

    request = json.loads(Path(sys.argv[1]).read_text())
    worktree = Path(request["worktree"]).resolve()
    prefixes = request["allowedPathPrefixes"]

    def normalized(raw):
        if not raw or raw.startswith("/") or raw.startswith("~"):
            return None
        parts = raw.split("/")
        if any(part in ("", ".", "..") for part in parts) or any(part.casefold() == ".git" for part in parts):
            return None
        return "/".join(parts)

    def allowed(path):
        path = normalized(path)
        if path is None:
            return False
        for prefix in prefixes:
            prefix = normalized(prefix[:-1] if prefix.endswith("/") else prefix)
            if prefix and (path == prefix or path.startswith(prefix + "/")):
                return True
        return False

    changed = []
    for item in request["files"]:
        relative = item["path"]
        if not allowed(relative):
            sys.stderr.write("path is outside the authorized write set\n")
            sys.exit(4)
        target = worktree / relative
        if any(p.is_symlink() for p in [target, *target.parents]):
            sys.exit("symlink in requested path")
        target = target.resolve()
        if worktree not in target.parents and target != worktree:
            sys.stderr.write("resolved path escaped the worktree\n")
            sys.exit(5)
        action = item["action"]
        if action == "delete":
            if target.exists() or target.is_symlink():
                target.unlink()
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(item.get("contents") or "")
        changed.append(relative)

    result = {
        "pid": os.getpid(),
        "paths": changed,
        "credentialKeys": present,
        "home": os.environ.get("HOME", ""),
    }
    Path(request["resultPath"]).write_text(json.dumps(result))
    """#
}

enum ManagedPublicationCommand {
  struct Output {
    var status: Int32
    var output: Data
    var error: Data
  }

  static func capture(
    binary: String, arguments: [String], directory: String, environment: [String: String], timeout: TimeInterval
  ) throws -> Output {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.environment = environment
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let stdout = root.appending(path: "stdout")
    let stderr = root.appending(path: "stderr")
    try Data().write(to: stdout)
    try Data().write(to: stderr)
    let out = try FileHandle(forWritingTo: stdout)
    let err = try FileHandle(forWritingTo: stderr)
    defer { try? out.close(); try? err.close() }
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    if process.isRunning {
      process.terminate()
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      throw ManagedPublicationError.isolationFailure("Process timed out: \(binary)")
    }
    process.waitUntilExit()
    guard try out.offset() < 32 * 1024 * 1024, try err.offset() < 32 * 1024 * 1024 else {
      throw ManagedPublicationError.isolationFailure("Process output exceeded limit")
    }
    let output = try Data(contentsOf: stdout)
    let error = try Data(contentsOf: stderr)
    return Output(status: process.terminationStatus, output: output, error: error)
  }
}

enum ManagedPublicationGit {
  static func run(
    _ arguments: [String], directory: String, gitBinary: String, environment: [String: String]? = nil
  ) throws -> String {
    let env = environment ?? [
      "PATH": "/usr/bin:/bin",
      "HOME": NSTemporaryDirectory(),
      "GIT_TERMINAL_PROMPT": "0",
      "GIT_CONFIG_NOSYSTEM": "1",
    ]
    let result = try ManagedPublicationCommand.capture(
      binary: gitBinary, arguments: ["-c", "core.hooksPath=/dev/null"] + arguments, directory: directory, environment: env, timeout: 20)
    let text = String(data: result.output, encoding: .utf8) ?? ""
    guard result.status == 0 else {
      let err = String(data: result.error, encoding: .utf8) ?? ""
      throw ManagedPublicationError.validationFailed("git \(arguments.joined(separator: " ")) failed: \(err)\(text)")
    }
    return text
  }

  static func head(repository: String, gitBinary: String) throws -> String {
    try run(["rev-parse", "HEAD"], directory: repository, gitBinary: gitBinary)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func addWorktree(repository: String, path: String, baseline: String, gitBinary: String) throws {
    try FileManager.default.createDirectory(
      at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    _ = try run(
      ["worktree", "add", "--detach", path, baseline], directory: repository, gitBinary: gitBinary)
  }

  static func stageAndDiff(worktree: String, gitBinary: String) throws -> (paths: [String], patch: String) {
    _ = try run(["add", "-A"], directory: worktree, gitBinary: gitBinary)
    let names = try run(["diff", "--cached", "--name-only"], directory: worktree, gitBinary: gitBinary)
    let patch = try run(["diff", "--cached", "--binary"], directory: worktree, gitBinary: gitBinary)
    let paths = names.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    return (paths, patch)
  }

  static func commitPublication(
    worktree: String, branch: String, message: String, gitBinary: String
  ) throws -> String {
    // Commit only the already validated index in the detached worktree.
    _ = try run(
      [
        "-c", "user.name=Loki Publication", "-c", "user.email=loki@localhost",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
        "commit", "-m", message,
      ], directory: worktree, gitBinary: gitBinary)
    return try head(repository: worktree, gitBinary: gitBinary)
  }
}

enum ManagedPublicationPatchProcess {
  static func generate(
    repository: String, storeRoot: URL, draftID: String, diff: ManagedPublicationDiff,
    authorization: ManagedPublicationAuthorization, gitBinary: String
  ) throws -> ManagedPublicationPatchArtifact {
    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") else {
      throw ManagedPublicationError.isolationFailure("sandbox-exec is required for patch generation.")
    }
    guard let python = ManagedPublicationIsolation.resolvePythonBinary() else {
      throw ManagedPublicationError.isolationFailure("python3 is required for isolated patch generation.")
    }
    let current = try ManagedPublicationGit.head(repository: repository, gitBinary: gitBinary)
    guard current == authorization.baselineCommit else {
      throw ManagedPublicationError.validationFailed("Repository baseline drifted before patch generation.")
    }
    for file in diff.files {
      guard ManagedPublicationPath.isAllowed(file.path, prefixes: authorization.allowedPathPrefixes) else {
        throw ManagedPublicationError.validationFailed("Change path \(file.path) is outside the allowlist.")
      }
    }

    let root = storeRoot.appending(path: "drafts", directoryHint: .isDirectory)
      .appending(path: ManagedPublicationHash.sha256(draftID) + "-" + UUID().uuidString, directoryHint: .isDirectory)
    let worktree = root.appending(path: "worktree", directoryHint: .isDirectory)
    let scratch = root.appending(path: "scratch", directoryHint: .isDirectory)
    let home = root.appending(path: "home", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try ManagedPublicationGit.addWorktree(
      repository: repository, path: worktree.path, baseline: authorization.baselineCommit, gitBinary: gitBinary)

    let requestURL = scratch.appending(path: "request.json")
    let resultURL = scratch.appending(path: "result.json")
    let scriptURL = scratch.appending(path: "generate.py")
    let request: [String: Any] = [
      "worktree": ManagedPublicationIsolation.resolved(worktree.path),
      "allowedPathPrefixes": authorization.allowedPathPrefixes,
      "files": diff.files.map { file -> [String: Any] in
        var item: [String: Any] = ["path": file.path, "action": file.action.rawValue]
        if let contents = file.contents { item["contents"] = contents }
        return item
      },
      "resultPath": ManagedPublicationIsolation.resolved(resultURL.path),
    ]
    try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]).write(to: requestURL)
    try ManagedPublicationIsolation.generatorScript.write(to: scriptURL, atomically: true, encoding: .utf8)

    let writable = [
      ManagedPublicationIsolation.resolved(worktree.path),
      ManagedPublicationIsolation.resolved(scratch.path),
      ManagedPublicationIsolation.resolved(home.path),
    ]
    let environment = ManagedPublicationIsolation.sanitizedEnvironment(
      home: ManagedPublicationIsolation.resolved(home.path),
      scratch: ManagedPublicationIsolation.resolved(scratch.path))
    if ManagedPublicationIsolation.containsCredentials(environment) {
      throw ManagedPublicationError.isolationFailure("Sanitized environment still contains credentials.")
    }
    let launched = try ManagedPublicationCommand.capture(
      binary: "/usr/bin/sandbox-exec",
      arguments: [
        "-p", ManagedPublicationIsolation.sandboxProfile(binary: python, writable: writable),
        python, "-IS", scriptURL.path, requestURL.path,
      ],
      directory: worktree.path, environment: environment, timeout: 20)
    guard launched.status == 0 else {
      let err = String(data: launched.error, encoding: .utf8) ?? ""
      throw ManagedPublicationError.isolationFailure("Isolated generator failed: \(err)")
    }
    let resultData = try Data(contentsOf: resultURL)
    guard let result = try JSONSerialization.jsonObject(with: resultData) as? [String: Any],
      let pid = result["pid"] as? Int
    else { throw ManagedPublicationError.isolationFailure("Isolated generator wrote no result.") }
    if pid == Int(ProcessInfo.processInfo.processIdentifier) {
      throw ManagedPublicationError.isolationFailure("Patch generation did not cross a process boundary.")
    }
    if let keys = result["credentialKeys"] as? [String], !keys.isEmpty {
      throw ManagedPublicationError.isolationFailure("Generator reported write credentials.")
    }

    let produced = try ManagedPublicationGit.stageAndDiff(worktree: worktree.path, gitBinary: gitBinary)
    let patchURL = root.appending(path: "publication.patch")
    try produced.patch.write(to: patchURL, atomically: true, encoding: .utf8)
    return ManagedPublicationPatchArtifact(
      worktreePath: worktree.path, patchPath: patchURL.path,
      patchHash: ManagedPublicationHash.sha256(produced.patch), changedPaths: produced.paths,
      generatorPID: Int32(pid))
  }
}
