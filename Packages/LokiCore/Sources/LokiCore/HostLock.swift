import Darwin
import Foundation

/// Exclusive writer lock acquired before SwiftData opens the store.
public final class HostLock: @unchecked Sendable {
  public let storeURL: URL
  public let lockURL: URL
  public let pid: Int32
  private var fd: Int32
  private var released = false
  private static let registry = HostLockRegistry()

  private init(storeURL: URL, lockURL: URL, fd: Int32, pid: Int32) {
    self.storeURL = storeURL
    self.lockURL = lockURL
    self.fd = fd
    self.pid = pid
  }

  public static func acquire(storeURL: URL) throws -> HostLock {
    let lockURL = storeURL.appendingPathExtension("host-lock")
    try FileManager.default.createDirectory(
      at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let key = lockURL.standardizedFileURL.path
    guard registry.claim(key) else {
      throw HostError.lockHeld(pid: registry.holderPID(key) ?? getpid(), path: key)
    }
    let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      registry.release(key)
      throw HostError.lockFailed(String(cString: strerror(errno)))
    }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let holder = readPID(fd: fd)
      close(fd)
      registry.release(key)
      throw HostError.lockHeld(pid: holder, path: key)
    }
    let pid = getpid()
    let payload = Data("\(pid)\n".utf8)
    ftruncate(fd, 0)
    _ = payload.withUnsafeBytes { buffer in
      pwrite(fd, buffer.baseAddress, buffer.count, 0)
    }
    fsync(fd)
    registry.record(key, pid: pid)
    return HostLock(storeURL: storeURL, lockURL: lockURL, fd: fd, pid: pid)
  }

  public static func inspectHolder(storeURL: URL) -> Int32? {
    let lockURL = storeURL.appendingPathExtension("host-lock")
    let fd = open(lockURL.path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      flock(fd, LOCK_UN)
      return nil
    }
    return readPID(fd: fd)
  }

  public var isHeld: Bool { !released && fd >= 0 }

  public func release() {
    guard !released else { return }
    released = true
    if fd >= 0 {
      ftruncate(fd, 0)
      flock(fd, LOCK_UN)
      close(fd)
      fd = -1
    }
    Self.registry.release(lockURL.standardizedFileURL.path)
  }

  deinit { release() }

  private static func readPID(fd: Int32) -> Int32? {
    var buffer = [UInt8](repeating: 0, count: 32)
    let count = pread(fd, &buffer, buffer.count, 0)
    guard count > 0 else { return nil }
    let text = String(decoding: buffer.prefix(Int(count)), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return Int32(text)
  }
}

private final class HostLockRegistry: @unchecked Sendable {
  private let lock = NSLock()
  private var holders: [String: Int32] = [:]

  func claim(_ key: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if holders[key] != nil { return false }
    holders[key] = getpid()
    return true
  }

  func record(_ key: String, pid: Int32) {
    lock.lock()
    holders[key] = pid
    lock.unlock()
  }

  func holderPID(_ key: String) -> Int32? {
    lock.lock()
    defer { lock.unlock() }
    return holders[key]
  }

  func release(_ key: String) {
    lock.lock()
    holders.removeValue(forKey: key)
    lock.unlock()
  }
}
