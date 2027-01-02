import Darwin
import Foundation
import Synchronization

/// Owns an atomically spawned process group and signals by group ID.
@MainActor public final class OwnedProcess {
  public private(set) var pid: pid_t = 0
  private var input: FileHandle?
  private var output: FileHandle?
  private var reader: Task<Void, Never>?
  private let writer = DispatchQueue(label: "Loki.runtime.stdin")
  private var onWriteFailure: (@MainActor () -> Void)?
  public func start(binary: String, arguments: [String], directory: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    receive: @escaping @MainActor (Data) -> Void, exited: @escaping @MainActor (Int32) -> Void) throws {
    var incoming: [Int32] = [0, 0]
    var outgoing: [Int32] = [0, 0]
    guard pipe(&incoming) == 0 else { throw RuntimeFailure("Cannot create input pipe") }
    guard pipe(&outgoing) == 0 else {
      close(incoming[0])
      close(incoming[1])
      throw RuntimeFailure("Cannot create output pipe")
    }
    for fd in incoming + outgoing { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
      close(incoming[0])
      close(outgoing[1])
    }
    posix_spawn_file_actions_adddup2(&actions, incoming[0], STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&actions, outgoing[1], STDOUT_FILENO)
    // Diagnostics can contain provider details. Do not capture or log them.
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addchdir(&actions, directory)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attributes, 0)
    let strings = ([binary] + arguments).map { strdup($0) }
    defer { strings.forEach { free($0) } }
    var argv = strings + [nil]
    var child: pid_t = 0
    let environmentStrings = environment.map { strdup("\($0.key)=\($0.value)") }
    defer { environmentStrings.forEach { free($0) } }
    var childEnvironment = environmentStrings + [nil]
    let status = posix_spawn(&child, binary, &actions, &attributes, &argv, &childEnvironment)
    guard status == 0 else {
      close(incoming[1])
      close(outgoing[0])
      throw RuntimeFailure("无法启动 CLI（POSIX 错误 \(status)）")
    }
    pid = child
    onWriteFailure = { [weak self] in
      self?.stop()
      exited(-1)
    }
    _ = fcntl(incoming[1], F_SETNOSIGPIPE, 1)
    input = FileHandle(fileDescriptor: incoming[1], closeOnDealloc: true)
    let handle = FileHandle(fileDescriptor: outgoing[0], closeOnDealloc: true)
    output = handle
    let childPID = child
    // Separate GCD read and wait lanes let leader-exit cleanup kill descendants holding stdout open.
    let readQueue = DispatchQueue(label: "Loki.runtime.stdout")
    let waitQueue = DispatchQueue(label: "Loki.runtime.wait")
    reader = Task.detached { [weak self] in
      async let groupCleanup: Void = Self.performBlocking(on: waitQueue) {
        var info = siginfo_t()
        var result: Int32
        repeat {
          result = waitid(P_PID, id_t(childPID), &info, WEXITED | WNOWAIT)
        } while result == -1 && errno == EINTR
        // Keep the leader unreaped during group signaling so its ID cannot be reused.
        if result == 0 { killpg(childPID, SIGKILL) }
      }
      while let data = await Self.performBlocking(on: readQueue, { Self.readChunk(from: handle) }) {
        await receive(data)
      }
      await groupCleanup
      // Clear the signal target on MainActor before the kernel can reuse it.
      await self?.prepareToReap(childPID)
      let status = await Self.performBlocking(on: waitQueue) {
        var status: Int32 = 0
        while waitpid(childPID, &status, 0) == -1 && errno == EINTR {}
        return status
      }
      await exited(status)
    }
  }

  private nonisolated static func performBlocking<T: Sendable>(
    on queue: DispatchQueue, _ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: work()) }
    }
  }
  private nonisolated static func readChunk(from handle: FileHandle) -> Data? {
    var data = Data(count: 65536)
    let count = data.withUnsafeMutableBytes { buffer in
      var count: Int
      repeat {
        count = Darwin.read(handle.fileDescriptor, buffer.baseAddress, buffer.count)
      } while count < 0 && errno == EINTR
      return count
    }
    guard count > 0 else { return nil }
    data.count = count
    return data
  }
  public var isRunning: Bool { pid > 0 && input != nil }
  public func write(_ data: Data) throws {
    guard let input else { throw RuntimeFailure("CLI input is closed") }
    writer.async { [weak self] in
      do { try input.write(contentsOf: data) } catch {
        Task { @MainActor in self?.onWriteFailure?() }
      }
    }
  }
  func writeJSON(_ object: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: object)
    data.append(10)
    try write(data)
  }
  public func stop() {
    guard pid > 0 else { return }
    killpg(pid, SIGKILL)
    pid = 0
    if let input { writer.async { try? input.close() } }
    input = nil
  }
  private func prepareToReap(_ childPID: pid_t) {
    if pid == childPID { pid = 0 }
  }
  public func didExit() {
    pid = 0
    input = nil
    output = nil
  }
}

extension OwnedProcess {
  struct CapturedOutput {
    let status: Int32
    let output: Data
  }
  enum CaptureFailure: Error { case timeout, outputLimit, launch(Error) }
  static func capture(binary: String, arguments: [String], workdir: String, timeout: Duration,
    limit: Int? = 4 * 1024 * 1024, environment: [String: String] = ProcessInfo.processInfo.environment
  ) async throws -> CapturedOutput {
    let capture = Capture()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        do {
          try capture.start(binary: binary, arguments: arguments, workdir: workdir,
            timeout: timeout, limit: limit, environment: environment) { continuation.resume(with: $0) }
        } catch { continuation.resume(throwing: CaptureFailure.launch(error)) }
      }
    } onCancel: {
      Task { @MainActor in capture.finish(.failure(CancellationError())) }
    }
  }

  // The callback entry point preserves synchronous launch errors for existing probes.
  @MainActor final class Capture {
    private let process = OwnedProcess()
    private var completion: ((Result<CapturedOutput, Error>) -> Void)?
    private var deadline: Task<Void, Never>?
    private var output = Data()
    func start(binary: String, arguments: [String], workdir: String, timeout: Duration, limit: Int?,
      environment: [String: String] = ProcessInfo.processInfo.environment,
      completion: @escaping (Result<CapturedOutput, Error>) -> Void) throws {
      guard self.completion == nil else { throw RuntimeFailure("Capture is already running.") }
      try process.start(binary: binary, arguments: arguments, directory: workdir, environment: environment,
        receive: { [weak self] data in
          // A nil limit discards stdout, which can contain an OAuth URL.
          guard let self, let limit, self.completion != nil else { return }
          guard data.count <= limit - output.count else { finish(.failure(CaptureFailure.outputLimit)); return }
          output.append(data)
        }, exited: { [weak self] status in
          guard let self else { return }
          process.didExit()
          finish(.success(CapturedOutput(status: status, output: output)))
        })
      self.completion = completion
      deadline = Task { [weak self] in
        do { try await Task.sleep(for: timeout) } catch { return }
        self?.finish(.failure(CaptureFailure.timeout))
      }
    }
    func finish(_ result: Result<CapturedOutput, Error>) {
      guard let completion else { return }
      self.completion = nil
      deadline?.cancel()
      process.stop()
      output = Data()
      completion(result)
    }
  }
}

@MainActor final class TextCommandProbe<Value> {
  private let capture = OwnedProcess.Capture()
  private var terminal = false
  func start(binary: String, arguments: [String], directory: String, timeout: Duration, limit: Int,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    unavailable: String, timedOut: String, oversized: String, parse: @escaping (String) -> Value,
    completion: @escaping (Result<Value, Error>) -> Void) throws {
    guard !terminal else { return }
    try capture.start(binary: binary, arguments: arguments, workdir: directory, timeout: timeout,
      limit: limit, environment: environment) { [weak self] result in
      self?.terminal = true
      completion(result.flatMap { output in
        guard output.status == 0, let text = String(data: output.output, encoding: .utf8)
        else { return .failure(RuntimeFailure(unavailable)) }
        return .success(parse(text))
      }.mapError { error in
        switch error {
        case OwnedProcess.CaptureFailure.timeout: RuntimeFailure(timedOut)
        case OwnedProcess.CaptureFailure.outputLimit: RuntimeFailure(oversized)
        default: error
        }
      })
    }
  }

  func cancel(_ message: String) {
    terminal = true
    capture.finish(.failure(RuntimeFailure(message)))
  }
}

public struct RuntimeFailure: Error, LocalizedError, Sendable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// Inode and nanosecond mtime detect an atomic same-size binary replacement.
struct ExecutableIdentity: Equatable {
  let path: String
  private let device: Int32
  private let inode: UInt64
  private let size: Int64
  private let modifiedSeconds: Int
  private let modifiedNanoseconds: Int
  init?(_ binary: String) {
    guard let resolved = realpath(binary, nil) else { return nil }
    defer { free(resolved) }
    var info = stat()
    guard lstat(resolved, &info) == 0, access(resolved, X_OK) == 0,
      info.st_mode & S_IFMT == S_IFREG else { return nil }
    path = String(cString: resolved)
    device = info.st_dev
    inode = info.st_ino
    size = info.st_size
    modifiedSeconds = info.st_mtimespec.tv_sec
    modifiedNanoseconds = info.st_mtimespec.tv_nsec
  }
}

public enum RuntimeDiscovery {
  /// Finder does not import shell startup files. Preserve the caller's PATH
  /// (especially the per-session loki-ctl directory) before interpreter fallbacks.
  static func launchEnvironment(_ runtime: RuntimeKind, binary: String,
    base: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String: String] {
    guard runtime == .pi else { return base }
    var result = base
    var paths = (base["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
    let folder = URL(filePath: binary).deletingLastPathComponent().path
    for path in [folder, "/opt/homebrew/bin", "/usr/local/bin"] where !paths.contains(path) && !path.contains(":") {
      paths.append(path)
    }
    result["PATH"] = paths.joined(separator: ":")
    return result
  }

  private struct DiscoveryKey: Hashable, Sendable {
    let runtime: RuntimeKind
    let path: String
    let home: String
  }
  private struct DiscoveryEntry: Sendable {
    let binary: String?
    let expires: ContinuousClock.Instant
  }
  private static let cache = Mutex([DiscoveryKey: DiscoveryEntry]())
  private static let home = FileManager.default.homeDirectoryForCurrentUser.path
  public static func find(_ runtime: RuntimeKind, override: String = "", refresh: Bool = false) -> String? {
    // An explicit path must reflect installation/removal immediately.
    func executable(_ path: String) -> Bool {
      var directory: ObjCBool = false
      return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
        && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
    guard runtime != .local else { return nil }
    if !override.isEmpty { return override.hasPrefix("/") && executable(override) ? override : nil }
    let path = getenv("PATH").map { String(cString: $0) } ?? ""
    let key = DiscoveryKey(runtime: runtime, path: path, home: home)
    let now = ContinuousClock.now
    if !refresh, let entry = cache.withLock({ $0[key] }), entry.expires > now { return entry.binary }
    let binary = find(runtime, override: "", path: key.path, home: key.home, isExecutable: executable)
    cache.withLock {
      if $0.count >= 64 { $0.removeAll(keepingCapacity: true) }
      $0[key] = DiscoveryEntry(binary: binary, expires: now.advanced(by: .seconds(15)))
    }
    return binary
  }
  public static func find(_ runtime: RuntimeKind, override: String, path: String, home: String,
    isExecutable: (String) -> Bool) -> String? {
    guard runtime != .local else { return nil }
    if !override.isEmpty { return override.hasPrefix("/") && isExecutable(override) ? override : nil }
    let names: [String]
    switch runtime {
    case .local: return nil
    case .codex: names = ["codex"]
    case .claude: names = ["claude"]
    case .pi: names = ["pi", "omp"]
    case .opencode: names = ["opencode"]
    case .agy: names = ["agy", "antigravity"]
    }
    let directories =
      path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
      + [
        "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin",
        "\(home)/.npm-global/bin",
        "/Applications/Codex.app/Contents/Resources",
        "/Applications/Codex.app/Contents/Resources/bin",
        "/Applications/ChatGPT.app/Contents/Resources",
        "\(home)/Applications/Codex.app/Contents/Resources",
        "\(home)/Applications/Codex.app/Contents/Resources/bin",
        "\(home)/Applications/ChatGPT.app/Contents/Resources",
        "\(home)/Applications/ChatGPT.app/Contents/Resources/bin",
        "/Applications/ChatGPT.app/Contents/Resources/bin",
      ]
    return directories.flatMap { directory in names.map { directory + "/" + $0 } }
      .first { isExecutable($0) }
  }
}
