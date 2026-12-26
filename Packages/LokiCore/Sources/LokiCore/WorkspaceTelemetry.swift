import Darwin
import Foundation
import SystemConfiguration

public struct GitChangedFile: Identifiable, Equatable, Sendable {
  public let id: String
  public let path: String
  public let status: String
  public let added: Int
  public let deleted: Int

  public init(path: String, status: String, added: Int, deleted: Int) {
    id = path
    self.path = path
    self.status = status
    self.added = added
    self.deleted = deleted
  }
}

public struct GitWorkspaceSnapshot: Equatable, Sendable {
  public let directory: String
  public let isGitRepo: Bool
  public let branch: String
  public let upstream: String?
  public let addedLines: Int
  public let deletedLines: Int
  public let changedFiles: [GitChangedFile]
  public let localBranches: [String]
  public let fetchedAt: Date

  public init(directory: String, isGitRepo: Bool, branch: String, upstream: String?,
    addedLines: Int, deletedLines: Int, changedFiles: [GitChangedFile], localBranches: [String],
    fetchedAt: Date = .now) {
    self.directory = directory
    self.isGitRepo = isGitRepo
    self.branch = branch
    self.upstream = upstream
    self.addedLines = addedLines
    self.deletedLines = deletedLines
    self.changedFiles = changedFiles
    self.localBranches = localBranches
    self.fetchedAt = fetchedAt
  }

  public static func nonRepo(directory: String) -> GitWorkspaceSnapshot {
    GitWorkspaceSnapshot(directory: directory, isGitRepo: false, branch: "", upstream: nil,
      addedLines: 0, deletedLines: 0, changedFiles: [], localBranches: [])
  }
}

public enum GitWorkspaceInspector {
  private static func git(_ arguments: [String], in directory: String) throws -> String {
    guard !directory.isEmpty else { throw RuntimeFailure("Missing Git working directory.") }
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_TERMINAL_PROMPT"] = "0"
    if arguments.first != "checkout" { environment["GIT_OPTIONAL_LOCKS"] = "0" }
    let result = try ManagedPublicationCommand.capture(binary: "/usr/bin/git", arguments: arguments,
      directory: directory, environment: environment, timeout: 4)
    let output = String(decoding: result.output, as: UTF8.self)
    guard result.status == 0 else {
      let detail = (String(decoding: result.error, as: UTF8.self) + "\n" + output)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw RuntimeFailure(detail.isEmpty ? "Git exited with status \(result.status)." : detail)
    }
    return output
  }

  public static func inspect(directory: String) async -> GitWorkspaceSnapshot {
    await Task.detached(priority: .utility) {
      func read(_ arguments: String...) -> String? {
        try? git(arguments, in: directory).trimmingCharacters(in: .newlines)
      }
      guard read("rev-parse", "--is-inside-work-tree") == "true" else { return .nonRepo(directory: directory) }
      let branch = read("symbolic-ref", "--short", "HEAD") ?? read("rev-parse", "--short", "HEAD") ?? ""
      let upstream = read("rev-parse", "--abbrev-ref", "@{u}")
      let status = read("status", "--porcelain=v1", "-z", "-uall") ?? ""
      let stats = read("diff", "--numstat", "-z", "HEAD")
        ?? ((read("diff", "--numstat", "-z") ?? "") + (read("diff", "--cached", "--numstat", "-z") ?? ""))
      let branches = read("branch", "--format=%(refname:short)") ?? ""
      let files = changedFiles(status: status, stats: stats)
      return GitWorkspaceSnapshot(directory: directory, isGitRepo: true, branch: branch, upstream: upstream,
        addedLines: files.reduce(0) { $0 + $1.added }, deletedLines: files.reduce(0) { $0 + $1.deleted },
        changedFiles: files, localBranches: branches.split(whereSeparator: \.isNewline).map(String.init))
    }.value
  }

  // NUL-terminated Git output preserves spaces, tabs, newlines and literal " -> " in paths.
  private static func changedFiles(status: String, stats: String) -> [GitChangedFile] {
    var counts: [String: (added: Int, deleted: Int)] = [:]
    var rows = stats.split(separator: "\0").makeIterator()
    while let row = rows.next() {
      let fields = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
      guard fields.count == 3 else { continue }
      var path = fields[2]
      if path.isEmpty {
        // numstat -z puts both old and new paths after the empty field.
        guard rows.next() != nil, let destination = rows.next() else { break }
        path = destination
      }
      counts[String(path), default: (0, 0)].added += Int(fields[0]) ?? 0
      counts[String(path), default: (0, 0)].deleted += Int(fields[1]) ?? 0
    }
    var files: [GitChangedFile] = []
    var records = status.split(separator: "\0").makeIterator()
    while let record = records.next() {
      let code = record.prefix(2).trimmingCharacters(in: .whitespaces)
      let path = String(record.dropFirst(3))
      guard !code.isEmpty, !path.isEmpty else { continue }
      var lines = counts.removeValue(forKey: path) ?? (added: 0, deleted: 0)
      if code.contains("R") || code.contains("C") {
        // Porcelain -z is destination first. Diff may classify a heavily edited rename as delete/add.
        if let old = records.next(), code.contains("R"), let previous = counts.removeValue(forKey: String(old)) {
          lines.added += previous.added
          lines.deleted += previous.deleted
        }
      }
      let kind = code == "??" ? code : String(code.prefix(1))
      files.append(GitChangedFile(path: path, status: kind, added: lines.added, deleted: lines.deleted))
    }
    return files
  }

  public static func switchBranch(_ branch: String, in directory: String) async throws {
    let name = branch.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else {
      throw RuntimeFailure("Invalid Git branch name.")
    }
    try await Task.detached(priority: .userInitiated) {
      do {
        // Trailing -- prevents checkout from restoring a file when the branch is missing.
        _ = try git(["checkout", name, "--"], in: directory)
      } catch ManagedPublicationError.isolationFailure(let message) {
        throw RuntimeFailure("Git checkout failed: \(message)")
      } catch {
        throw RuntimeFailure("Git checkout failed: \(error.localizedDescription)")
      }
    }.value
  }
}

public struct MachineLoadSample: Equatable, Sendable {
  public let cpuPercent: Double
  public let memoryUsedBytes: UInt64
  public let memoryTotalBytes: UInt64
  public let diskUsedBytes: UInt64
  public let diskTotalBytes: UInt64
  public let diskFreeBytes: UInt64
  public let hostName: String
  public let sampledAt: Date

  public init(cpuPercent: Double, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64,
    diskUsedBytes: UInt64, diskTotalBytes: UInt64, diskFreeBytes: UInt64, hostName: String,
    sampledAt: Date = .now) {
    self.cpuPercent = cpuPercent
    self.memoryUsedBytes = memoryUsedBytes
    self.memoryTotalBytes = memoryTotalBytes
    self.diskUsedBytes = diskUsedBytes
    self.diskTotalBytes = diskTotalBytes
    self.diskFreeBytes = diskFreeBytes
    self.hostName = hostName
    self.sampledAt = sampledAt
  }
}

public actor MachineLoadSampler {
  public static let localComputerName: String = {
    if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
      return name
    }
    var buffer = [CChar](repeating: 0, count: 256)
    if gethostname(&buffer, buffer.count) == 0 {
      let raw = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
      if !raw.isEmpty { return raw }
    }
    return "这台 Mac"
  }()

  private var previous: host_cpu_load_info?
  public init() {}

  public func sample(diskPath: String = "/") -> MachineLoadSample {
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let memory = ProcessInfo.processInfo.physicalMemory
    let disk = try? URL(filePath: diskPath).resourceValues(forKeys: [
      .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    let total = UInt64(clamping: disk?.volumeTotalCapacity ?? 0)
    let available = disk?.volumeAvailableCapacityForImportantUsage ?? Int64(disk?.volumeAvailableCapacity ?? 0)
    let free = min(total, UInt64(clamping: available))
    return MachineLoadSample(cpuPercent: cpuPercent(host), memoryUsedBytes: min(memoryUsed(host), memory),
      memoryTotalBytes: memory, diskUsedBytes: total - free, diskTotalBytes: total, diskFreeBytes: free,
      hostName: Self.localComputerName)
  }

  private func cpuPercent(_ host: host_t) -> Double {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard status == KERN_SUCCESS else { return 0 }
    let old = (previous ?? host_cpu_load_info()).cpu_ticks
    previous = info
    let ticks = info.cpu_ticks
    let busy = Double(ticks.0 &- old.0) + Double(ticks.1 &- old.1) + Double(ticks.3 &- old.3)
    let total = busy + Double(ticks.2 &- old.2)
    return total > 0 ? min(100, max(0, busy / total * 100)) : 0
  }

  private func memoryUsed(_ host: host_t) -> UInt64 {
    var info = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(host, HOST_VM_INFO64, $0, &count)
      }
    }
    guard status == KERN_SUCCESS else { return 0 }
    let used = UInt64(info.active_count) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
    return used * UInt64(getpagesize())
  }
}

public struct ContextWindowUsage: Codable, Equatable, Sendable {
  public let usedTokens: Int
  public let maxTokens: Int?
  public let inputTokens: Int?
  public let cachedInputTokens: Int?
  public let outputTokens: Int?
  public let isEstimated: Bool

  public init(usedTokens: Int, maxTokens: Int? = nil, inputTokens: Int? = nil,
    cachedInputTokens: Int? = nil, outputTokens: Int? = nil, isEstimated: Bool = false) {
    self.usedTokens = usedTokens
    self.maxTokens = maxTokens
    self.inputTokens = inputTokens
    self.cachedInputTokens = cachedInputTokens
    self.outputTokens = outputTokens
    self.isEstimated = isEstimated
  }

  public var usedPercentage: Double? {
    guard let maxTokens, maxTokens > 0 else { return nil }
    return min(100, max(0, Double(usedTokens) / Double(maxTokens) * 100))
  }

  public var formattedSummary: String {
    func compact(_ tokens: Int) -> String {
      if tokens >= 1_000_000 { return String(format: "%.1fM", Double(tokens) / 1_000_000) }
      if tokens >= 1_000 { return String(format: "%.0fk", Double(tokens) / 1_000) }
      return String(tokens)
    }
    let used = compact(usedTokens)
    if let maxTokens, maxTokens > 0 { return "\(used) / \(compact(maxTokens))" }
    return isEstimated ? "估算 \(used)" : used
  }
}
