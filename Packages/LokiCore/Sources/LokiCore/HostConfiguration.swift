import Foundation

public enum HostRole: String, Codable, Sendable {
  case inProcess
  case independent
  case client
}

public enum HostError: Error, Equatable, LocalizedError, Sendable {
  case lockHeld(pid: Int32?, path: String)
  case lockFailed(String)
  case notOpen
  case stopped
  case unauthorized
  case commandRejected(String)
  case snapshotUnavailable
  case transport(String)
  case registrationDisabled
  case inDoubt(UUID)

  public var errorDescription: String? {
    switch self {
    case .lockHeld(let pid, let path):
      if let pid { return "本地存储已被进程 \(pid) 锁定：\(path)" }
      return "本地存储已被其他 Host 锁定：\(path)"
    case .lockFailed(let reason):
      return "无法取得本地存储锁：\(reason)"
    case .notOpen:
      return "Host 尚未打开本地存储。"
    case .stopped:
      return "Host 已停止领取新工作。"
    case .unauthorized:
      return "XPC 对端未通过同应用校验。"
    case .commandRejected(let reason):
      return reason
    case .snapshotUnavailable:
      return "无法生成工作区快照。"
    case .transport(let reason):
      return reason
    case .registrationDisabled:
      return "登录项注册未开启。"
    case .inDoubt(let id):
      return "命令 \(id.uuidString) 上次执行结果不明，请先重取快照。"
    }
  }
}

public struct HostConfiguration: Equatable, Sendable {
  public var storeURL: URL
  public var role: HostRole
  public var preferIndependentHost: Bool
  public var allowLoginItemRegistration: Bool
  public var enforcePeerCodeSigning: Bool
  public var xpcServiceName: String
  public var appBundleIdentifier: String
  public var hostBundleIdentifier: String
  public var backgroundInterval: Duration
  public var drainTimeout: Duration

  public static let defaultAppBundleIdentifier = "com.gofenix.Grollia"
  public static let defaultHostBundleIdentifier = "com.gofenix.Grollia.Host"
  public static let defaultXPCServiceName = "com.gofenix.Grollia.host"

  public init(
    storeURL: URL,
    role: HostRole = .inProcess,
    preferIndependentHost: Bool = false,
    allowLoginItemRegistration: Bool = false,
    enforcePeerCodeSigning: Bool = true,
    xpcServiceName: String = HostConfiguration.defaultXPCServiceName,
    appBundleIdentifier: String = HostConfiguration.defaultAppBundleIdentifier,
    hostBundleIdentifier: String = HostConfiguration.defaultHostBundleIdentifier,
    backgroundInterval: Duration = .seconds(30),
    drainTimeout: Duration = .seconds(8)
  ) {
    self.storeURL = storeURL
    self.role = role
    self.preferIndependentHost = preferIndependentHost
    self.allowLoginItemRegistration = allowLoginItemRegistration
    self.enforcePeerCodeSigning = enforcePeerCodeSigning
    self.xpcServiceName = xpcServiceName
    self.appBundleIdentifier = appBundleIdentifier
    self.hostBundleIdentifier = hostBundleIdentifier
    self.backgroundInterval = backgroundInterval
    self.drainTimeout = drainTimeout
  }

  public static func resolvedStoreURL(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    defaultToUserStore: Bool = false
  ) throws -> URL {
    if let path = environment["LOKI_STORE_PATH"] ?? environment["IORI_STORE_PATH"]
      ?? environment["GROLLIA_STORE_PATH"], !path.isEmpty
    {
      return URL(filePath: path)
    }
    guard defaultToUserStore else {
      throw HostError.lockFailed("未指定隔离存储路径。")
    }
    return try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appending(path: "Grollia", directoryHint: .isDirectory)
      .appending(path: "Grollia.store")
  }

  public static func fromEnvironment(
    _ environment: [String: String] = ProcessInfo.processInfo.environment,
    defaultToUserStore: Bool = false
  ) throws -> HostConfiguration {
    let store = try resolvedStoreURL(environment: environment, defaultToUserStore: defaultToUserStore)
    let role = HostRole(rawValue: environment["LOKI_HOST_ROLE"] ?? "") ?? .inProcess
    let independent = environment["LOKI_INDEPENDENT_HOST"] == "1" || role == .independent
      || role == .client
    // Registration stays off unless the operator sets both the allow bit and an explicit request.
    let allowRegister = environment["LOKI_ALLOW_LOGIN_ITEM_REGISTRATION"] == "1"
    return HostConfiguration(
      storeURL: store, role: independent ? (role == .client ? .client : .independent) : .inProcess,
      preferIndependentHost: independent, allowLoginItemRegistration: allowRegister)
  }

  public var lockURL: URL { storeURL.appendingPathExtension("host-lock") }
  public var journalURL: URL { storeURL.appendingPathExtension("host-journal.json") }
  public var allowedPeerIdentifiers: Set<String> {
    [appBundleIdentifier, hostBundleIdentifier]
  }
}
