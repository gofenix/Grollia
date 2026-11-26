import Darwin
import Foundation

/// One child process group, created atomically by posix_spawn. Never signals by name.
@MainActor public final class OwnedProcess {
  public private(set) var pid: pid_t = 0
  private var input: FileHandle?
  private var output: FileHandle?
  private var reader: Task<Void, Never>?
  private let writer = DispatchQueue(label: "Iori.runtime.stdin")
  private var onWriteFailure: (@MainActor () -> Void)?

  public func start(
    binary: String, arguments: [String], directory: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    receive: @escaping @MainActor (Data) -> Void,
    exited: @escaping @MainActor (Int32) -> Void
  ) throws {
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
    let environmentStrings = environment.map {
      strdup("\($0.key)=\($0.value)")
    }
    defer { environmentStrings.forEach { free($0) } }
    var childEnvironment = environmentStrings + [nil]
    let status = posix_spawn(&child, binary, &actions, &attributes, &argv, &childEnvironment)
    guard status == 0 else {
      close(incoming[1])
      close(outgoing[0])
      throw RuntimeFailure("Could not launch CLI (POSIX error \(status))")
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
    let groupCleanup = Task.detached {
      var info = siginfo_t()
      var result: Int32
      repeat {
        result = waitid(P_PID, id_t(childPID), &info, WEXITED | WNOWAIT)
      } while result == -1 && errno == EINTR
      // Keep the group leader unreaped while signaling. Its id cannot be
      // reused for an unrelated process group during this cleanup.
      if result == 0 { kill(-childPID, SIGKILL) }
    }
    reader = Task.detached { [weak self] in
      var bytes = [UInt8](repeating: 0, count: 65536)
      while true {
        let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { break }
        await receive(Data(bytes.prefix(count)))
      }
      await groupCleanup.value
      await self?.prepareToReap()
      var status: Int32 = 0
      while waitpid(childPID, &status, 0) == -1 && errno == EINTR {}
      await exited(status)
    }
  }

  /// Whether the child is still there to receive another turn.
  public var isRunning: Bool { pid > 0 && input != nil }

  public func write(_ data: Data) throws {
    guard let input else { throw RuntimeFailure("CLI input is closed") }
    writer.async { [weak self] in
      do { try input.write(contentsOf: data) } catch {
        Task { @MainActor in self?.onWriteFailure?() }
      }
    }
  }

  public func stop() {
    guard pid > 0 else { return }
    // The group id is exclusively the child we spawned with SETPGROUP.
    kill(-pid, SIGKILL)
    pid = 0
    if let input { writer.async { try? input.close() } }
    input = nil
  }

  private func prepareToReap() { pid = 0 }

  public func didExit() {
    pid = 0
    input = nil
    output = nil
  }
}

public struct RuntimeFailure: Error, LocalizedError, Sendable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

public enum RuntimeDiscovery {
  public static func find(_ runtime: RuntimeKind, override: String = "") -> String? {
    find(runtime, override: override, path: ProcessInfo.processInfo.environment["PATH"] ?? "",
      home: FileManager.default.homeDirectoryForCurrentUser.path) { path in
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
          && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
      }
  }
  public static func find(_ runtime: RuntimeKind, override: String, path: String, home: String,
    isExecutable: (String) -> Bool) -> String? {
    if !override.isEmpty {
      return override.hasPrefix("/") && isExecutable(override) ? override : nil
    }
    let names: [String]
    switch runtime {
    case .codex: names = ["codex"]
    case .claude: names = ["claude"]
    case .pi: names = ["pi", "omp"]
    case .agy: names = ["agy"]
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
