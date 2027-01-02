import Foundation

public struct HomeLabConfig: Codable, Sendable, Equatable {
  public static var root: URL {
    FileManager.default.homeDirectoryForCurrentUser.appending(path: ".loki/homelab")
  }
  public var enabled: Bool
  public var preventSleep: Bool
  public var sharedThreads: [String: Bool]

  public init(enabled: Bool = false, preventSleep: Bool = false, sharedThreads: [String: Bool] = [:]) {
    self.enabled = enabled
    self.preventSleep = preventSleep
    self.sharedThreads = sharedThreads
  }

  public static func load(root: URL = root) throws -> Self {
    let file = root.appending(path: "config.json")
    if FileManager.default.fileExists(atPath: file.path) {
      return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
    // Only migrate the GUI domain, never a helper's unrelated standard defaults.
    guard root == Self.root,
      let defaults = UserDefaults.standard.persistentDomain(forName: HostConfiguration.defaultAppBundleIdentifier),
      defaults["homeLab.enabled"] != nil else { return Self() }
    let config = Self(enabled: defaults["homeLab.enabled"] as? Bool ?? false,
      preventSleep: defaults["homeLab.preventSleep"] as? Bool ?? false,
      sharedThreads: defaults["homeLab.sharedThreads.v1"] as? [String: Bool] ?? [:])
    try config.save(root: root)
    return config
  }

  public func save(root: URL = root) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = root.appending(path: "config.json")
    let temp = root.appending(path: UUID().uuidString)
    guard fm.createFile(atPath: temp.path, contents: try JSONEncoder().encode(self),
      attributes: [.posixPermissions: 0o600]) else { throw HomeLabError.unavailable }
    defer { try? fm.removeItem(at: temp) }
    guard rename(temp.path, file.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
  }
}
