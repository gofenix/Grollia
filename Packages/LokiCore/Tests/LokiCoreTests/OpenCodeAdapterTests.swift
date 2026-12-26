import Foundation
import Network
import Testing

@testable import LokiCore

@MainActor struct OpenCodeAdapterTests {
  private typealias Wire = OpenCodeProtocol
  private typealias Discovery = OpenCodeServiceDiscovery

  @Test func modelAndPermissionPayloads() throws {
    let slug = "magpie/codex/gpt-6.3-astra"
    let parts = try #require(Wire.splitModelSlug(slug))
    #expect(parts.providerID == "magpie")
    #expect(parts.modelID == "codex/gpt-6.3-astra")
    for invalid in ["", "abc", "/abc", "abc/"] {
      #expect(Wire.modelPayload(slug: invalid, effort: "low") == nil)
    }
    for effort in ["", "default", "t3:default", "high"] {
      let payload = try #require(Wire.modelPayload(slug: slug, effort: effort) as? [String: String])
      var expected = ["providerID": "magpie", "id": "codex/gpt-6.3-astra"]
      if effort == "high" { expected["variant"] = effort }
      #expect(payload == expected)
    }
    func rules(_ mode: BotPermissionMode, readOnly: Bool = false) -> [String] {
      Wire.permissionRules(permissionMode: mode.rawValue, readOnly: readOnly).map { rule in
        #expect(rule["resource"] == "*")
        return (rule["action"] ?? "") + " " + (rule["effect"] ?? "")
      }
    }
    #expect(rules(.bypassPermissions) == ["* allow"])
    #expect(rules(.dontAsk) == ["* deny"])
    #expect(rules(.default) == ["shell ask", "edit ask", "external_directory ask"])
    #expect(rules(.acceptEdits) == ["shell ask", "edit allow", "external_directory ask"])
    #expect(rules(.plan) == ["edit deny", "shell ask", "external_directory ask"])
    #expect(rules(.bypassPermissions, readOnly: true) == rules(.plan))
  }

  @Test func imagePayloads() throws {
    let stored = try AttachmentStore.store(.init(filename: "my image.png", mimeType: "image/png", data: Data([1])))
    defer { AttachmentStore.remove(stored) }
    let local = Wire.promptFiles(images: AttachmentStore.images(of: [stored], includeBytes: false))
    #expect(local.first?["uri"] as? String == stored.url.absoluteString)
    #expect(local.first?["name"] as? String == "my image.png")
    for ext in ["png", "jpeg", "gif", "webp"] {
      let file = Wire.promptFiles(images: [.init(mediaType: "image/\(ext)", data: Data([1, 2, 3]))]).first
      #expect(file?["uri"] as? String == "data:image/\(ext);base64,AQID")
      #expect(file?["name"] as? String == "image.\(ext)")
    }
  }

  @Test func discoveryAndAuth() throws {
    #expect(Discovery.serviceFileURL(environment: ["XDG_STATE_HOME": "/tmp/state"]).path == "/tmp/state/opencode/service.json")
    #expect(Discovery.serviceFileURL(environment: ["HOME": "/tmp/home", "XDG_STATE_HOME": ""]).path
      == "/tmp/home/.local/state/opencode/service.json")
    let url = try #require(Discovery.parseServerURL(from: "OpenCode LISTENING ON \thttp://127.0.0.1:54321\nready"))
    #expect(url.absoluteString == "http://127.0.0.1:54321")
    #expect(Discovery.parseServerURL(from: "listening on file:///a") == nil)
    #expect(Discovery.isSupportedV2Version("opencode v2.5.1"))
    #expect(Discovery.isSupportedV2Version("3.0"))
    #expect(!Discovery.isSupportedV2Version("1.99.9"))
    #expect(!Discovery.isSupportedV2Version("unknown"))
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(#"{"url":"http://127.0.0.1:54321","password":"test","pid":42,"version":"2.1"}"#.utf8).write(to: file)
    let descriptor = try #require(Discovery.readServiceDescriptor(from: file))
    #expect(descriptor.url == url && descriptor.pid == 42 && descriptor.version == "2.1")
    #expect(descriptor.password == "test")
    try Data(#"{"url":"file:///tmp"}"#.utf8).write(to: file)
    #expect(Discovery.readServiceDescriptor(from: file) == nil)
    for password: String? in [nil, "", "test"] {
      let header = OpenCodeEndpoint(baseURL: url, password: password, version: "", external: true).authorizationHeader
      #expect(header == (password == "test" ? "Basic b3BlbmNvZGU6dGVzdA==" : nil))
    }
  }

  @Test func catalog() throws {
    let models = Data(#"""
      {"data":[
        {"providerID":"a","id":"foo/bar","name":"Foo","type":"chat","enabled":true,
         "variants":[{"id":"high"},{"id":"low"},{"id":"high"}],"limit":{"input":32,"context":64}},
        {"providerID":"a","id":"foo/bar","name":"Duplicate"},
        {"providerID":"b","id":"foo/bar","name":"Foo","limit":{"input":true,"context":99}},
        {"providerID":"b","id":"zero","limit":{"context":0}},
        {"providerID":"b","id":"bad","limit":{"input":-4,"context":false}},
        {"providerID":"a","id":"disabled","enabled":false},
        {"providerID":"a","id":"old","status":"deprecated"},
        {"providerID":"a","id":"embed","type":"embedding"}
      ]}
      """#.utf8)
    let providers = Data(#"{"data":[{"id":"a","name":"Alpha"},{"id":"b"}]}"#.utf8)
    let selection = Data(#"{"data":{"providerID":"b","id":"foo/bar"}}"#.utf8)
    let parsed = try OpenCodeCatalogProbe.parseCatalog(modelsData: models, providersData: providers, defaultData: selection)
    #expect(parsed.providerCount == 2)
    #expect(parsed.models.map(\.id) == ["a/foo/bar", "b/foo/bar", "b/zero", "b/bad"])
    #expect(parsed.models.map(\.name) == ["Foo · Alpha", "Foo · b", "zero", "bad"])
    #expect(parsed.models.filter(\.isDefault).map(\.id) == ["b/foo/bar"])
    #expect(parsed.models.first?.efforts == ["high", "low"])
    #expect(parsed.contextWindows == ["a/foo/bar": 32, "b/foo/bar": 99, "b/zero": 0])
    #expect(OpenCodeCatalogProbe.cachedContextWindow(for: "b/foo/bar") == 99)
    let fallback = try OpenCodeCatalogProbe.parseCatalog(modelsData: models, providersData: nil,
      defaultData: Data(#"{"data":null}"#.utf8))
    #expect(fallback.models.allSatisfy { !$0.isDefault })
    #expect(throws: RuntimeFailure.self) {
      try OpenCodeCatalogProbe.parseCatalog(modelsData: Data(), providersData: nil, defaultData: nil)
    }
  }

  @Test func incrementalSSE() {
    var parser = Wire.SSEEventParser()
    #expect(parser.feed(": comment\r").isEmpty)
    #expect(parser.feed("\nevent: message\r\nda").isEmpty)
    #expect(parser.feed("ta: {\"a\":1,\r\ndata: \"s\":\"你").isEmpty)
    let first = parser.feed("好\"}\r\n\r")
    #expect(first.count == 1)
    #expect(first.first?["s"] as? String == "你好")
    #expect(parser.feed("\ndata: invalid\n\ndata:{\"b\":2}\r\r").first?["b"] as? Int == 2)
    let wire = "data: {\"value\":\"🪶原文\"}\n\n"
    let frames = wire.utf8.compactMap { parser.feedByte($0) }
    #expect(frames.first?["value"] as? String == "🪶原文")
    #expect(parser.feed("data:{\"last\":true}").isEmpty)
    #expect(parser.finish().first?["last"] as? Bool == true)
    #expect(parser.finish().isEmpty)
  }

  @Test func sessionEvents() throws {
    var times: [String: ContinuousClock.Instant] = [:]
    var names: [String: String] = [:]
    var seen = false
    func parse(_ type: String, _ fields: [String: Any] = [:]) -> ([RuntimeEvent], Wire.ExecutionEnd?, PermissionRequest?) {
      let data = fields.merging(["sessionID": "s"]) { old, _ in old }
      return Wire.parseEvent(["type": type, "data": data], expectedSessionID: "s", contextWindow: 200_000,
        toolStartTimes: &times, toolNames: &names, receivedText: &seen)
    }
    #expect(parse("session.execution.succeeded", ["sessionID": "other"]).1 == nil)
    guard case .thinkingStarted = parse("session.reasoning.started").0.first,
      case .thinking("思考") = parse("session.reasoning.delta", ["delta": "思考"]).0.first,
      case .text("  raw\n") = parse("session.text.delta", ["delta": "  raw\n"]).0.first
    else { Issue.record("Missing streamed reasoning or text"); return }
    #expect(seen)
    #expect(parse("session.text.ended", ["text": "again"]).0.isEmpty)
    seen = false
    #expect(parse("session.text.delta", ["delta": ""]).0.isEmpty)
    guard case .text("fallback") = parse("session.text.ended", ["text": "fallback"]).0.first else {
      Issue.record("Missing final text"); return
    }
    #expect(seen)
    guard case .toolUse("i", "shell", "") = parse("session.tool.input.started", ["id": "i", "name": "shell"]).0.first,
      case .toolUse("i", "shell", #"{"cmd":"pwd"}"#) =
        parse("session.tool.called", ["id": "i", "input": ["cmd": "pwd"]]).0.first else {
      Issue.record("Missing tool inputs"); return
    }
    #expect(times["i"] != nil && names["i"] == "shell")
    let content = [["type": "text", "text": "one"], ["type": "file"], ["type": "text", "text": "two"]]
    guard case .toolResult("i", "one\ntwo", .success, let duration) =
      parse("session.tool.success", ["id": "i", "content": content]).0.first else {
      Issue.record("Missing tool output"); return
    }
    #expect((duration ?? -1) >= 0)
    #expect(times.isEmpty && names.isEmpty)
    for kind in ["aborted", "error"] {
      _ = parse("session.tool.called", ["id": "j"])
      let failure = parse("session.tool.failed", ["id": "j", "error": ["type": kind, "message": "why"]])
      guard case .toolResult("j", "why", let outcome, .some) = failure.0.first else {
        Issue.record("Missing failed tool"); return
      }
      #expect(outcome == (kind == "aborted" ? .cancelled : .failure))
    }
    let tokens: [String: Any] = ["input": 10, "output": 4, "reasoning": 2, "cache": ["read": 5, "write": 3]]
    for type in ["session.step.ended", "session.step.failed"] {
      guard case .usage(let usage) = parse(type, ["tokens": tokens]).0.first else {
        Issue.record("Missing usage"); return
      }
      #expect(usage == ContextWindowUsage(usedTokens: 24, maxTokens: 200_000, inputTokens: 18,
        cachedInputTokens: 5, outputTokens: 6))
    }
    #expect(parse("session.execution.succeeded").1 == .succeeded)
    #expect(parse("session.execution.interrupted").1 == .interrupted)
    #expect(parse("session.execution.failed", ["error": ["message": "oops"]]).1 == .failed("oops"))
    let question = try #require(parse("permission.asked", ["id": "q", "action": "shell",
      "resources": ["one", "two"], "message": "run?"]).2)
    #expect(question.requestID == .string("q"))
    #expect(question.method == "opencode/permission" && question.canApprove)
    #expect(question.detail == "shell\none\ntwo\nrun?")
  }

  @Test func externalCatalogAndInteractiveTurn() async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    let manager = server.manager
    let endpoint = try await manager.resolveEndpoint(binary: "/not-installed", directory: "/tmp")
    #expect(endpoint.external && endpoint.version == "2.5.1")
    let probe = OpenCodeCatalogProbe(serverManager: manager, urlSession: server.session)
    var result: Result<([RuntimeModel], String), Error>?
    let directory = "/tmp/中文 C++ folder&more"
    try probe.start(binary: "/not-installed", directory: directory) { result = $0 }
    try await eventually { result != nil }
    let catalog = try #require(result).get()
    #expect(catalog.0.first?.id == "loop/a/b" && catalog.0.first?.isDefault == true)
    #expect(catalog.1 == "OpenCode v2.5.1 · 1 个上游已连接，共 1 个模型。")
    #expect(OpenCodeCatalogProbe.cachedContextWindow(for: "loop/a/b") == 12345)
    let queries = server.requests.filter { ["/api/model", "/api/provider", "/api/model/default"].contains($0.path) }
    #expect(queries.count == 3 && queries.allSatisfy { $0.directory == directory })

    let adapter = OpenCodeAdapter(instructions: " raw\n", serverManager: manager, urlSession: server.session)
    defer { adapter.cancel() }
    adapter.model = "loop/a/b"
    adapter.effort = "high"
    adapter.permissionMode = "default"
    var id: String?
    var text = ""
    var done = 0
    var exits = 0
    var usage: ContextWindowUsage?
    adapter.onProcessExit = { exits += 1 }
    try adapter.start(binary: "/not-installed", directory: directory, sessionID: nil, prompt: "hello",
      images: [.init(mediaType: "image/png", data: Data([1, 2, 3]))], session: { id = $0 }) { event in
        switch event {
        case .text(let delta): text += delta
        case .usage(let current): usage = current
        case .error(let message): Issue.record("Unexpected failure \(message)")
        default: break
        }
      }
    try await eventually { server.stream != nil }
    #expect(server.requests.last?.path == "/api/event")
    server.openStream()
    try await eventually { server.prompt != nil }
    #expect(id == "s" && adapter.acceptsSteering)
    #expect(server.requests.suffix(4).map(\.route) == ["GET /api/event", "POST /api/session",
      "PUT /api/experimental/session/s/instructions/entries/loki", "POST /api/session/s/prompt"])
    let create = try #require(server.body("POST /api/session"))
    #expect((create["location"] as? [String: String])?["directory"] == directory)
    #expect(create["model"] as? [String: String] == ["providerID": "loop", "id": "a/b", "variant": "high"])
    #expect(create["permissions"] as? [[String: String]] == Wire.permissionRules(permissionMode: "default", readOnly: false))
    #expect(server.body("PUT /api/experimental/session/s/instructions/entries/loki")?["value"] as? String == " raw\n")
    let sent = try #require(server.body("POST /api/session/s/prompt"))
    #expect(sent["text"] as? String == "hello")
    #expect((sent["files"] as? [[String: String]])?.first?["uri"] == "data:image/png;base64,AQID")

    server.event("session.text.delta", ["delta": "  🪶\n"])
    server.event("session.step.ended", ["tokens": ["input": 9]])
    server.event("permission.asked", ["id": "yes", "action": "edit"])
    server.event("permission.asked", ["id": "no", "action": "shell"])
    try await eventually { adapter.permissions.count == 2 }
    #expect(text == "  🪶\n" && usage?.maxTokens == 12345)
    let questions = adapter.permissions
    adapter.answer(questions[0], approve: true)
    adapter.answer(questions[0], approve: false)
    adapter.answer(questions[1], approve: false)
    #expect(adapter.permissions.isEmpty)
    try adapter.steer("more") { event in
      switch event {
      case .text(let delta): text += delta
      case .done: done += 1
      case .error(let message): Issue.record("Steering failed \(message)")
      default: break
      }
    }
    try await eventually {
      server.requests.filter { $0.path.hasSuffix("/reply") }.count == 2
        && server.body("POST /api/session/s/prompt")?["delivery"] as? String == "steer"
    }
    #expect(server.body("POST /api/session/s/permission/yes/reply")?["decision"] as? String == "once")
    #expect(server.body("POST /api/session/s/permission/no/reply")?["decision"] as? String == "reject")
    #expect(server.body("POST /api/session/s/prompt")?["text"] as? String == "more")
    #expect(server.prompt != nil)
    server.event("session.text.delta", ["delta": "after"])
    server.event("session.execution.succeeded")
    try await eventually { exits == 1 }
    server.completePrompt()
    #expect(text == "  🪶\nafter" && done == 1 && !adapter.acceptsSteering)
    adapter.cancel()
    #expect(exits == 1 && !server.requests.contains { $0.path.hasSuffix("/interrupt") })
    manager.shutdown()
    let after = try await manager.resolveEndpoint(binary: "/not-installed", directory: "/tmp")
    #expect(after.external && after.baseURL == endpoint.baseURL)
    #expect(server.requests.allSatisfy { $0.authenticated })
  }

  @Test(arguments: ["bypassPermissions", "dontAsk", "readOnly"])
  func resumeAutoReplyAndInterrupt(mode: String) async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    let adapter = OpenCodeAdapter(serverManager: server.manager, urlSession: server.session)
    defer { adapter.cancel() }
    adapter.model = "new/nested/model"
    adapter.readOnly = mode == "readOnly"
    if mode == "dontAsk" { adapter.permissionMode = mode }
    var resumed: String?
    var exits = 0
    adapter.onProcessExit = { exits += 1 }
    try adapter.start(binary: "/not-installed", directory: "/tmp", sessionID: "s", prompt: "resume",
      images: [], session: { resumed = $0 }, emit: { _ in Issue.record("Unexpected event after cancel") })
    try await eventually { server.stream != nil }
    server.openStream()
    try await eventually { server.prompt != nil }
    #expect(resumed == "s")
    #expect(server.requests.suffix(5).map(\.route) == ["GET /api/session/s", "GET /api/session/s/form",
      "PATCH /api/session/s", "POST /api/session/s/model", "POST /api/session/s/prompt"])
    let patch = server.body("PATCH /api/session/s")
    #expect(patch?["permissions"] as? [[String: String]]
      == Wire.permissionRules(permissionMode: adapter.permissionMode, readOnly: adapter.readOnly))
    #expect(server.body("POST /api/session/s/model")?["model"] as? [String: String]
      == ["providerID": "new", "id": "nested/model"])
    server.completePrompt()
    server.event("permission.asked", ["id": "auto", "action": "shell"])
    let route = "POST /api/session/s/permission/auto/reply"
    try await eventually { server.body(route) != nil }
    #expect(server.body(route)?["decision"] as? String == (mode == "bypassPermissions" ? "once" : "reject"))
    #expect(adapter.permissions.isEmpty && adapter.acceptsSteering)
    adapter.cancel()
    adapter.cancel()
    try await eventually { server.requests.contains { $0.route == "POST /api/session/s/interrupt" } }
    #expect(server.requests.filter { $0.path.hasSuffix("/interrupt") }.count == 1)
    #expect(!adapter.acceptsSteering && !adapter.awaitingConfirmedExit && exits == 1)
    #expect(server.requests.allSatisfy { $0.authenticated })
  }

  @Test func cancellationBeforeHeadersAndRemoteInterrupt() async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    let early = OpenCodeAdapter(serverManager: server.manager, urlSession: server.session)
    var exits = 0
    early.onProcessExit = { exits += 1 }
    try early.start(binary: "/not-installed", directory: "/tmp", sessionID: nil, prompt: "cancel",
      images: [], session: { _ in Issue.record("Created session after cancellation") },
      emit: { _ in Issue.record("Emitted after cancellation") })
    try await eventually { server.stream != nil }
    early.cancel()
    #expect(exits == 1 && !early.acceptsSteering)
    server.openStream()
    server.stream = nil
    let adapter = OpenCodeAdapter(serverManager: server.manager, urlSession: server.session)
    defer { adapter.cancel() }
    var errors: [String] = []
    adapter.onProcessExit = { exits += 1 }
    try adapter.start(binary: "/not-installed", directory: "/tmp", sessionID: nil, prompt: "second",
      images: [], session: { _ in }) {
        if case .error(let message) = $0 { errors.append(message) }
      }
    try await eventually { server.stream != nil }
    server.openStream()
    try await eventually { server.prompt != nil }
    server.completePrompt()
    server.event("session.execution.interrupted")
    try await eventually { exits == 2 }
    #expect(errors == ["OpenCode 回合被中断。"])
    #expect(server.requests.filter { $0.route == "POST /api/session" }.count == 1)
    #expect(!server.requests.contains { $0.path.hasSuffix("/interrupt") })
  }

  @Test func fallbackEndpointsAndFailures() async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    server.legacy = true
    let probe = OpenCodeCatalogProbe(serverManager: server.manager, urlSession: server.session)
    var result: Result<([RuntimeModel], String), Error>?
    try probe.start(binary: "/not-installed", directory: "/tmp") { result = $0 }
    try await eventually { result != nil }
    let catalog = try #require(result).get()
    #expect(catalog.0.count == 1 && catalog.0.first?.isDefault == false)
    for id: String? in ["missing", nil] {
      server.stream = nil
      let adapter = OpenCodeAdapter(instructions: "test", serverManager: server.manager, urlSession: server.session)
      defer { adapter.cancel() }
      var errors: [String] = []
      try adapter.start(binary: "/not-installed", directory: "/tmp", sessionID: id, prompt: "hi",
        images: [], session: { value in #expect(value == "s") }) {
          if case .error(let message) = $0 { errors.append(message) }
        }
      try await eventually { server.stream != nil }
      server.openStream()
      if id == nil {
        try await eventually { server.prompt != nil }
        server.event("session.execution.failed", ["message": "failure \(Loopback.secret) \(Loopback.auth)"])
      }
      try await eventually { !errors.isEmpty }
      #expect(errors.count == 1 && !errors[0].contains(Loopback.secret) && !errors[0].contains(Loopback.auth))
      if id != nil { #expect(errors[0].contains("404") && server.prompt == nil) }
    }
  }
}

@MainActor private func eventually(_ ready: () -> Bool) async throws {
  let deadline = ContinuousClock.now + .seconds(5)
  while !ready() {
    try #require(ContinuousClock.now < deadline, "Loopback timed out")
    try await Task.sleep(for: .milliseconds(10))
  }
}

/// Hold event headers and the initial prompt independently so neither race can be hidden by a fast stub.
@MainActor private final class Loopback {
  static let secret = "fixture-pass"
  static let auth = "Basic " + Data("opencode:\(secret)".utf8).base64EncodedString()
  struct Request {
    let route: String
    let path: String
    let directory: String?
    let queryItems: [URLQueryItem]
    let authenticated: Bool
    let body: [String: Any]
  }
  private let listener: NWListener
  let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let session = URLSession(configuration: .ephemeral)
  lazy var manager = OpenCodeServerManager(serviceFileURL: file, urlSession: session)
  var requests: [Request] = []
  var stream: NWConnection?
  var prompt: NWConnection?
  var legacy = false
  var infoPID = 12345
  var pendingForms: [String] = []
  private var clients: [NWConnection] = []

  private init() throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { [weak self] connection in
      Task { @MainActor in
        guard let self else { connection.cancel(); return }
        self.clients.append(connection)
        connection.start(queue: .main)
        self.read(connection, Data())
      }
    }
    listener.start(queue: .main)
  }

  static func start() async throws -> Loopback {
    let server = try Loopback()
    do {
      try await eventually { (server.listener.port?.rawValue ?? 0) > 0 }
      let port = try #require(server.listener.port)
      let descriptor: [String: Any] = ["url": "http://127.0.0.1:\(port.rawValue)", "password": secret,
        "version": "2.0", "pid": 12345]
      try JSONSerialization.data(withJSONObject: descriptor).write(to: server.file)
      return server
    } catch {
      server.stop()
      throw error
    }
  }

  func stop() {
    manager.shutdown()
    session.invalidateAndCancel()
    listener.cancel()
    clients.forEach { $0.cancel() }
    try? FileManager.default.removeItem(at: file)
  }

  func body(_ route: String) -> [String: Any]? { requests.last { $0.route == route }?.body }

  private func read(_ connection: NWConnection, _ data: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, _, _ in
      guard let chunk, !chunk.isEmpty else { return }
      Task { @MainActor in
        guard let self else { return }
        let bytes = data + chunk
        guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else { self.read(connection, bytes); return }
        let header = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = header[0].split(separator: " ")
        guard parts.count >= 2,
          let url = URLComponents(string: parts[1].replacingOccurrences(of: "+", with: "%20")) else { return }
        var headers: [String: String] = [:]
        for line in header.dropFirst() {
          let pair = line.split(separator: ":", maxSplits: 1)
          if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        let body = bytes[end.upperBound...]
        guard body.count >= (Int(headers["content-length"] ?? "") ?? 0) else { self.read(connection, bytes); return }
        let request = Request(route: "\(parts[0]) \(url.path)", path: url.path,
          directory: url.queryItems?.first { $0.name == "location[directory]" }?.value,
          queryItems: url.queryItems ?? [],
          authenticated: headers["authorization"] == Self.auth,
          body: (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
        self.requests.append(request)
        self.handle(request, connection)
      }
    }
  }

  private func handle(_ request: Request, _ connection: NWConnection) {
    guard request.authenticated else { respond(connection, "{}", 401); return }
    switch request.route {
    case "GET /api/info": respond(connection, #"{"version":"2.5.1","pid":\#(infoPID)}"#)
    case "GET /api/model":
      respond(connection, #"{"data":[{"providerID":"loop","id":"a/b","name":"AB","limit":{"input":12345}}]}"#)
    case "GET /api/provider": respond(connection, #"{"data":[{"id":"loop","name":"Loop"}]}"#, legacy ? 404 : 200)
    case "GET /api/model/default":
      respond(connection, legacy ? #"{"data":null}"# : #"{"data":{"providerID":"loop","id":"a/b"}}"#)
    case "GET /api/event": stream = connection
    case "POST /api/session": respond(connection, legacy ? #"{"id":"s"}"# : #"{"data":{"id":"s"}}"#)
    case "GET /api/session/s": respond(connection, #"{"id":"s"}"#)
    case "GET /api/session/s/form":
      let payload: [String: Any] = ["data": pendingForms.map { ["id": $0, "sessionID": "s"] }]
      let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(#"{"data":[]}"#.utf8)
      respond(connection, String(decoding: data, as: UTF8.self))
    case "GET /api/session/missing": respond(connection, Self.secret, 404)
    case "PUT /api/experimental/session/s/instructions/entries/loki": respond(connection, "{}", legacy ? 405 : 200)
    case "POST /api/session/s/prompt" where request.body["delivery"] == nil: prompt = connection
    default: respond(connection, "{}")
    }
  }

  private func respond(_ connection: NWConnection, _ body: String, _ status: Int = 200) {
    let response = "HTTP/1.1 \(status) Response\r\nConnection: close\r\nContent-Type: application/json\r\n"
      + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
  }

  func completePrompt() {
    if let prompt { respond(prompt, "{}") }
    prompt = nil
  }

  func openStream() {
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n: ready\r\n\r\n"
    stream?.send(content: Data(header.utf8), completion: .idempotent)
  }

  func rawEvent(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { Issue.record("Invalid event"); return }
    stream?.send(content: Data("data: ".utf8) + data + Data("\r\n\r\n".utf8), completion: .idempotent)
  }

  func event(_ type: String, _ fields: [String: Any] = [:]) {
    rawEvent(["type": type, "data": fields.merging(["sessionID": "s"]) { old, _ in old }])
  }
}

extension OpenCodeAdapterTests {
  @Test func cancelsInteractiveFormDuringTurnAndOnResume() async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    server.pendingForms = ["frm_stale"]
    let adapter = OpenCodeAdapter(serverManager: server.manager, urlSession: server.session)
    defer { adapter.cancel() }
    var text = ""
    var done = 0
    var exits = 0
    adapter.onProcessExit = { exits += 1 }
    try adapter.start(binary: "/not-installed", directory: "/tmp", sessionID: "s", prompt: "continue",
      images: [], session: { _ in }) { event in
        switch event {
        case .text(let delta): text += delta
        case .done: done += 1
        case .error(let message): Issue.record("Unexpected error: \(message)")
        default: break
        }
      }
    try await eventually { server.stream != nil }
    server.openStream()
    try await eventually { server.prompt != nil }

    let staleDelete = try #require(server.requests.first { $0.route == "DELETE /api/session/s/form/frm_stale" })
    #expect(staleDelete.queryItems.first { $0.name == "message" }?.value == Wire.unsupportedFormMessage)
    let deleteIdx = try #require(server.requests.firstIndex { $0.route == "DELETE /api/session/s/form/frm_stale" })
    let promptIdx = try #require(server.requests.firstIndex { $0.route == "POST /api/session/s/prompt" })
    #expect(deleteIdx < promptIdx)

    // Live form.created event (including duplicate) cancels once and never blocks completion.
    server.rawEvent(["type": "form.created", "data": ["form": ["id": "frm_other", "sessionID": "other"]]])
    server.rawEvent(["type": "form.created", "data": ["form": ["id": "frm_live", "sessionID": "s"]]])
    server.rawEvent(["type": "form.created", "data": ["form": ["id": "frm_live", "sessionID": "s"]]])
    try await eventually { server.requests.contains { $0.route == "DELETE /api/session/s/form/frm_live" } }
    #expect(!server.requests.contains { $0.route == "DELETE /api/session/s/form/frm_other" })
    #expect(server.requests.filter { $0.route == "DELETE /api/session/s/form/frm_live" }.count == 1)
    let liveDelete = try #require(server.requests.first { $0.route == "DELETE /api/session/s/form/frm_live" })
    #expect(liveDelete.queryItems.first { $0.name == "message" }?.value == Wire.unsupportedFormMessage)

    server.event("session.text.delta", ["delta": "Plain text question"])
    server.event("session.execution.succeeded")
    try await eventually { exits == 1 }
    server.completePrompt()
    #expect(text == "Plain text question" && done == 1)
  }

  @Test func managedChildReuseAndShutdown() async throws {
    let server = try await Loopback.start()
    defer { server.stop() }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "opencode")
    try #"""
      #!/usr/bin/python3 -u
      import base64, http.server, os, re, sys
      if sys.argv[1:] == ["--version"]:
          print(os.environ.get("TEST_VERSION", "2.5.1"))
          sys.exit(0)
      assert sys.argv[1:3] == ["serve", "--hostname=127.0.0.1"]
      assert sys.argv[3].startswith("--port=")
      assert os.environ["OPENCODE_CONFIG_CONTENT"] == '{"fixture":true}'
      password = os.environ["OPENCODE_SERVER_PASSWORD"]
      assert password == os.environ["OPENCODE_PASSWORD"] and re.fullmatch("[0-9a-f]{64}", password)
      auth = "Basic " + base64.b64encode(("opencode:" + password).encode()).decode()
      class Info(http.server.BaseHTTPRequestHandler):
          def do_GET(self):
              assert self.path == "/api/info" and self.headers.get("Authorization") == auth
              self.send_response(200)
              self.end_headers()
              self.wfile.write(b'{"version":"2.5.1"}')
      port = int(sys.argv[3].split("=")[1])
      httpd = http.server.HTTPServer(("127.0.0.1", port), Info)
      with open("launches", "a") as f: print(os.getpid(), file=f)
      print("OpenCode listening on http://127.0.0.1:" + str(port))
      httpd.serve_forever()
      """#.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    var environment = ProcessInfo.processInfo.environment
    environment["OPENCODE_CONFIG_CONTENT"] = #"{"fixture":true}"#
    let manager = OpenCodeServerManager(serviceFileURL: server.file, urlSession: server.session, environment: environment)
    defer { manager.shutdown() }
    async let first = manager.resolveEndpoint(binary: binary.path, directory: root.path, isCustomBinaryOverride: true)
    async let second = manager.resolveEndpoint(binary: binary.path, directory: root.path, isCustomBinaryOverride: true)
    let (a, b) = try await (first, second)
    #expect(!a.external && !b.external && a.baseURL == b.baseURL && a.version == "2.5.1")
    let cached = try await manager.resolveEndpoint(binary: binary.path, directory: root.path, isCustomBinaryOverride: true)
    #expect(cached.baseURL == a.baseURL && !cached.external)
    #expect(server.requests.isEmpty)
    let launches = try String(contentsOf: root.appending(path: "launches"), encoding: .utf8).split(separator: "\n")
    try #require(launches.count == 1)
    let pid = try #require(Int32(launches[0]))
    manager.shutdown()
    try await eventually { kill(pid, 0) == -1 && errno == ESRCH }

    environment["TEST_VERSION"] = "1.9.4"
    let old = OpenCodeServerManager(serviceFileURL: server.file, urlSession: server.session, environment: environment)
    defer { old.shutdown() }
    server.infoPID = 54321
    do {
      _ = try await old.resolveEndpoint(binary: binary.path, directory: root.path)
      Issue.record("Accepted mismatched service PID or OpenCode v1")
    } catch let failure as RuntimeFailure {
      #expect(failure.message == "当前 OpenCode CLI 版本为 1.9.4，Loki 需要 OpenCode v2（>= 2.0）才能接入。请升级 opencode 后重试。")
    }
    #expect(server.requests.map(\.route) == ["GET /api/info"])
  }
}
