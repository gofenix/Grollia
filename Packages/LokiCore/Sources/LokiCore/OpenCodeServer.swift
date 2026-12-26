import Darwin
import Foundation
import Security

public struct OpenCodeEndpoint: Equatable, Sendable {
  public let baseURL: URL
  public let password: String?
  public let version: String
  public let external: Bool

  public var authorizationHeader: String? {
    guard let password, !password.isEmpty else { return nil }
    return "Basic " + Data("opencode:\(password)".utf8).base64EncodedString()
  }

  func request(_ method: String, _ path: String, directory: String? = nil,
    queryItems: [URLQueryItem] = [],
    body: [String: Any]? = nil, timeout: TimeInterval = 30) throws -> URLRequest {
    var url = baseURL.appending(path: "api/" + path)
    var items = queryItems
    if let directory {
      items.insert(URLQueryItem(name: "location[directory]", value: directory), at: 0)
    }
    if !items.isEmpty {
      url.append(queryItems: items)
      // URLSearchParams on the server interprets a literal plus as a space.
      if items.contains(where: { ($0.value ?? "").contains("+") }),
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        url = parts.url ?? url
      }
    }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = method
    request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    return request
  }

  // Diagnostics must never include a descriptor, request headers or a server response body.
  func data(_ request: URLRequest, using session: URLSession, ignoring: Set<Int> = []) async throws -> Data {
    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    if ignoring.contains(status) { return Data() }
    guard (200...299).contains(status) else {
      throw RuntimeFailure("OpenCode 请求失败（HTTP \(status)）。")
    }
    return data
  }
}

public enum OpenCodeServiceDiscovery {
  public static func serviceFileURL(environment: [String: String]) -> URL {
    if let state = environment["XDG_STATE_HOME"], !state.isEmpty {
      return URL(filePath: state).appending(path: "opencode/service.json")
    }
    let home = environment["HOME"].map { URL(filePath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
    return home.appending(path: ".local/state/opencode/service.json")
  }

  public static func readServiceDescriptor(from url: URL) -> (url: URL, password: String?, pid: Int?, version: String?)? {
    struct Descriptor: Decodable {
      let url: URL
      let password: String?
      let pid: Int?
      let version: String?
    }
    guard let data = try? Data(contentsOf: url),
      let descriptor = try? JSONDecoder().decode(Descriptor.self, from: data),
      let scheme = descriptor.url.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = descriptor.url.host, !host.isEmpty, descriptor.url.user == nil, descriptor.url.password == nil
    else { return nil }
    return (descriptor.url, descriptor.password, descriptor.pid, descriptor.version)
  }

  public static func parseServerURL(from stdout: String) -> URL? {
    let pattern = #/listening on\s+(https?://[^\s]+)/#.ignoresCase()
    guard let match = stdout.firstMatch(of: pattern) else { return nil }
    return URL(string: String(match.1))
  }

  public static func isSupportedV2Version(_ version: String) -> Bool {
    (CLIVersion.parse(version)?.major ?? 0) >= 2
  }
}

@MainActor public final class OpenCodeServerManager {
  public static let shared = OpenCodeServerManager()
  private let serviceFile: URL
  private let urlSession: URLSession
  private let environment: [String: String]
  private var managed: [String: (process: OwnedProcess, endpoint: OpenCodeEndpoint)] = [:]
  private var pending: [String: Launch] = [:]
  private var generation = 0

  // Catalog refresh and a turn can race to start the same binary.
  @MainActor private final class Launch {
    let process = OwnedProcess()
    var task: Task<OpenCodeEndpoint, Error>?
    var waiters = Set<UUID>()
    var stdout = ""
    var listening = false
  }

  public init(serviceFileURL: URL? = nil, urlSession: URLSession = .shared,
    environment: [String: String] = ProcessInfo.processInfo.environment) {
    serviceFile = serviceFileURL ?? OpenCodeServiceDiscovery.serviceFileURL(environment: environment)
    self.urlSession = urlSession
    self.environment = environment
  }

  public func resolveEndpoint(binary: String, directory: String,
    isCustomBinaryOverride: Bool = false) async throws -> OpenCodeEndpoint {
    let current = generation
    try Task.checkCancellation()
    if !isCustomBinaryOverride, let descriptor = OpenCodeServiceDiscovery.readServiceDescriptor(from: serviceFile) {
      let endpoint = OpenCodeEndpoint(baseURL: descriptor.url, password: descriptor.password,
        version: descriptor.version ?? "", external: true)
      if let verified = await probe(endpoint, pid: descriptor.pid) {
        try Task.checkCancellation()
        guard generation == current else { throw CancellationError() }
        return verified
      }
    }
    try Task.checkCancellation()
    guard generation == current else { throw CancellationError() }
    let launch = pending[binary] ?? Launch()
    let token = UUID()
    launch.waiters.insert(token)
    if launch.task == nil {
      pending[binary] = launch
      launch.task = Task {
        defer {
          if pending[binary] === launch { pending[binary] = nil }
          launch.task = nil
        }
        try Task.checkCancellation()
        if let cached = managed[binary] {
          let verified = await probe(cached.endpoint)
          try Task.checkCancellation()
          if let verified, cached.process.isRunning { return verified }
          cached.process.stop()
          managed[binary] = nil
        }
        return try await start(launch, binary: binary, directory: directory)
      }
    }
    guard let task = launch.task else { throw CancellationError() }
    return try await withTaskCancellationHandler {
      let endpoint = try await task.value
      try Task.checkCancellation()
      guard generation == current else { throw CancellationError() }
      return endpoint
    } onCancel: {
      Task { @MainActor in
        launch.waiters.remove(token)
        if launch.waiters.isEmpty, self.pending[binary] === launch {
          self.pending[binary] = nil
          task.cancel()
          launch.process.stop()
        }
      }
    }
  }

  public func shutdown() {
    generation += 1
    for launch in pending.values {
      launch.task?.cancel()
      launch.process.stop()
    }
    pending.removeAll()
    for server in managed.values { server.process.stop() }
    managed.removeAll()
  }

  private func probe(_ endpoint: OpenCodeEndpoint, pid: Int? = nil, timeout: TimeInterval = 2.5) async -> OpenCodeEndpoint? {
    struct Info: Decodable { let version: String; let pid: Int? }
    guard let request = try? endpoint.request("GET", "info", timeout: timeout),
      let (data, response) = try? await urlSession.data(for: request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let info = try? JSONDecoder().decode(Info.self, from: data),
      OpenCodeServiceDiscovery.isSupportedV2Version(info.version),
      pid == nil || info.pid == nil || info.pid == pid else { return nil }
    return OpenCodeEndpoint(baseURL: endpoint.baseURL, password: endpoint.password,
      version: info.version, external: endpoint.external)
  }

  private func start(_ launch: Launch, binary: String, directory: String) async throws -> OpenCodeEndpoint {
    if let output = try? await OwnedProcess.capture(binary: binary, arguments: ["--version"],
      workdir: directory, timeout: .seconds(5), limit: 4096, environment: environment),
      let parsed = CLIVersion.parse(String(decoding: output.output, as: UTF8.self)), parsed.major < 2 {
      let version = "\(parsed.major).\(parsed.minor).\(parsed.patch)"
      throw RuntimeFailure("当前 OpenCode CLI 版本为 \(version)，Loki 需要 OpenCode v2（>= 2.0）才能接入。请升级 opencode 后重试。")
    }
    try Task.checkCancellation()
    let port = try Self.loopbackPort()
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess,
      let url = URL(string: "http://127.0.0.1:\(port)") else {
      throw RuntimeFailure("无法初始化 OpenCode 服务。")
    }
    let password = bytes.map { String(format: "%02x", $0) }.joined()
    let endpoint = OpenCodeEndpoint(baseURL: url, password: password, version: "", external: false)
    var env = environment
    env["OPENCODE_PASSWORD"] = password
    env["OPENCODE_SERVER_PASSWORD"] = password
    let process = launch.process
    try process.start(binary: binary, arguments: ["serve", "--hostname=127.0.0.1", "--port=\(port)"],
      directory: directory, environment: env, receive: { [weak launch] chunk in
        guard let launch, !launch.listening else { return }
        launch.stdout += String(decoding: chunk, as: UTF8.self)
        // Only use the advertised URL as a readiness signal. Never send credentials to it.
        if let advertised = OpenCodeServiceDiscovery.parseServerURL(from: launch.stdout),
          advertised.port == Int(port) {
          launch.listening = true
          launch.stdout = ""
        } else { launch.stdout = String(launch.stdout.suffix(4096)) }
      }, exited: { [weak process, weak self] _ in
        process?.didExit()
        if self?.managed[binary]?.process === process { self?.managed[binary] = nil }
      })
    let deadline = ContinuousClock.now + .seconds(15)
    do {
      while process.isRunning, ContinuousClock.now < deadline {
        try Task.checkCancellation()
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let timeout = max(0.01, min(2.5, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18))
        if let verified = await probe(endpoint, timeout: timeout), launch.listening, process.isRunning,
          ContinuousClock.now < deadline {
          try Task.checkCancellation()
          managed[binary] = (process, verified)
          return verified
        }
        try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(100)), clock: .continuous)
      }
      throw RuntimeFailure(process.isRunning ? "等待 OpenCode 服务启动超时。" : "OpenCode 服务在启动时退出。")
    } catch {
      process.stop()
      throw error
    }
  }

  private static func loopbackPort() throws -> UInt16 {
    let failure = RuntimeFailure("无法为 OpenCode 分配本地端口。")
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw failure }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    var length = socklen_t(address.sin_len)
    try withUnsafeMutablePointer(to: &address) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        guard bind(fd, $0, length) == 0, getsockname(fd, $0, &length) == 0 else { throw failure }
      }
    }
    return UInt16(bigEndian: address.sin_port)
  }
}

func openCodeCount(_ value: Any?) -> Int? {
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
    let count = Int(number.stringValue), count >= 0 else { return nil }
  return count
}

@MainActor public final class OpenCodeCatalogProbe {
  private static var contextWindows: [String: Int] = [:]
  public static func cachedContextWindow(for slug: String) -> Int? { contextWindows[slug] }
  public static func recordContextWindows(_ map: [String: Int]) {
    contextWindows.merge(map) { _, new in new }
  }

  private let serverManager: OpenCodeServerManager
  private let urlSession: URLSession
  private var task: Task<Void, Never>?

  public init(serverManager: OpenCodeServerManager = .shared, urlSession: URLSession = .shared) {
    self.serverManager = serverManager
    self.urlSession = urlSession
  }

  public func start(binary: String, directory: String,
    completion: @escaping (Result<([RuntimeModel], String), Error>) -> Void) throws {
    cancel()
    task = Task {
      do {
        let endpoint = try await serverManager.resolveEndpoint(binary: binary, directory: directory)
        let session = urlSession
        async let models = endpoint.data(endpoint.request("GET", "model", directory: directory), using: session)
        async let providers = try? endpoint.data(endpoint.request("GET", "provider", directory: directory), using: session)
        async let defaults = try? endpoint.data(endpoint.request("GET", "model/default", directory: directory), using: session)
        let payload = try await (models, providers, defaults)
        try Task.checkCancellation()
        var catalog = try Self.parseCatalog(modelsData: payload.0, providersData: payload.1, defaultData: payload.2)
        // OpenCode v2 lazily warms a brand-new location directory; retry once if empty.
        if catalog.models.isEmpty {
          try await Task.sleep(for: .milliseconds(400))
          try Task.checkCancellation()
          let retryModels = try await endpoint.data(endpoint.request("GET", "model", directory: directory), using: session)
          let retryProviders = try? await endpoint.data(endpoint.request("GET", "provider", directory: directory), using: session)
          let retryDefaults = try? await endpoint.data(endpoint.request("GET", "model/default", directory: directory), using: session)
          try Task.checkCancellation()
          catalog = try Self.parseCatalog(modelsData: retryModels, providersData: retryProviders, defaultData: retryDefaults)
        }
        let status = catalog.models.isEmpty
          ? "OpenCode v\(endpoint.version) 已连接，但未返回可用模型。"
          : "OpenCode v\(endpoint.version) · \(catalog.providerCount) 个上游已连接，共 \(catalog.models.count) 个模型。"
        completion(.success((catalog.models, status)))
      } catch {
        completion(.failure(error as? RuntimeFailure ?? RuntimeFailure(
          Task.isCancelled ? "已取消读取模型目录。" : "无法读取 OpenCode 模型目录。")))
      }
    }
  }

  public func cancel() {
    task?.cancel()
    task = nil
  }

  public static func parseCatalog(modelsData: Data, providersData: Data?, defaultData: Data?) throws
    -> (models: [RuntimeModel], contextWindows: [String: Int], providerCount: Int) {
    typealias Row = [String: Any]
    func payload(_ data: Data?) -> Any? {
      guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? Row else { return nil }
      return object["data"]
    }
    guard let rows = payload(modelsData) as? [Row] else {
      throw RuntimeFailure("OpenCode 返回的模型目录格式无效。")
    }
    var providers: [String: String] = [:]
    for row in payload(providersData) as? [Row] ?? [] {
      if let id = row["id"] as? String { providers[id] = row["name"] as? String ?? id }
    }
    let selection = payload(defaultData) as? Row
    var seen = Set<String>()
    var windows: [String: Int] = [:]
    var entries: [(model: RuntimeModel, provider: String)] = []
    for row in rows {
      guard row["enabled"] as? Bool != false, row["status"] as? String != "deprecated",
        row["type"] == nil || row["type"] as? String == "chat",
        let provider = row["providerID"] as? String, !provider.isEmpty,
        let id = row["id"] as? String, !id.isEmpty else { continue }
      let slug = "\(provider)/\(id)"
      guard seen.insert(slug).inserted else { continue }
      var variants = Set<String>()
      let efforts = (row["variants"] as? [Row] ?? []).compactMap { $0["id"] as? String }
        .filter { variants.insert($0).inserted }
      let limit = row["limit"] as? Row
      windows[slug] = openCodeCount(limit?["input"]) ?? openCodeCount(limit?["context"])
      let isDefault = selection?["providerID"] as? String == provider && selection?["id"] as? String == id
      let model = RuntimeModel(id: slug, name: row["name"] as? String ?? id, efforts: efforts, isDefault: isDefault)
      entries.append((model, provider))
    }
    let grouped = Dictionary(grouping: entries, by: { $0.model.name })
    let models = entries.map { model, provider in
      guard (grouped[model.name]?.count ?? 0) > 1 else { return model }
      return RuntimeModel(id: model.id, name: "\(model.name) · \(providers[provider] ?? provider)",
        efforts: model.efforts, isDefault: model.isDefault)
    }
    recordContextWindows(windows)
    return (models, windows, providers.isEmpty ? Set(entries.map(\.provider)).count : providers.count)
  }
}
