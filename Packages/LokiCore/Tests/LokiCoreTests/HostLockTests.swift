import Darwin
import Foundation
import Testing

@testable import LokiCore

struct HostLockTests {
  @Test func exclusiveLockRejectsSecondHolderBeforeStoreExists() throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = directory.appending(path: "Lock.store")
    let first = try HostLock.acquire(storeURL: store)
    defer { first.release() }
    #expect(!FileManager.default.fileExists(atPath: store.path))
    #expect(throws: HostError.self) {
      _ = try HostLock.acquire(storeURL: store)
    }
    #expect(first.isHeld)
    #expect(HostLock.inspectHolder(storeURL: store) == nil || HostLock.inspectHolder(storeURL: store) == getpid())
  }

  @Test func crossProcessHolderBlocksOpenAndLeavesNoStore() throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = directory.appending(path: "Cross.store")
    let lockURL = store.appendingPathExtension("host-lock")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    holder.arguments = [
      "-c",
      """
      import fcntl, os, sys, time
      path = sys.argv[1]
      fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o644)
      fcntl.flock(fd, fcntl.LOCK_EX)
      os.ftruncate(fd, 0)
      os.write(fd, str(os.getpid()).encode())
      print("held", flush=True)
      time.sleep(20)
      """,
      lockURL.path,
    ]
    let pipe = Pipe()
    holder.standardOutput = pipe
    try holder.run()
    defer {
      holder.terminate()
      holder.waitUntilExit()
    }
    let deadline = Date().addingTimeInterval(5)
    var ready = false
    while Date() < deadline {
      let data = pipe.fileHandleForReading.availableData
      if String(decoding: data, as: UTF8.self).contains("held") {
        ready = true
        break
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    #expect(ready)
    #expect(throws: HostError.self) {
      _ = try HostLock.acquire(storeURL: store)
    }
    #expect(!FileManager.default.fileExists(atPath: store.path))
    #expect(HostLock.inspectHolder(storeURL: store) != nil)
  }
}

func isolatedDirectory() throws -> URL {
  let directory = FileManager.default.temporaryDirectory
    .appending(path: "loki-pa-host-\(UUID().uuidString)", directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return directory
}
