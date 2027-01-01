import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct CapabilityTests {
  @Test func discoveryPrecedenceAndUnavailableAreHonest() {
    let files: Set<String> = ["/custom/codex", "/shell/codex", "/home/.local/bin/codex", "/apps/omp"]
    #expect(RuntimeDiscovery.find(.codex, override: "/custom/codex", path: "/shell", home: "/home", isExecutable: files.contains) == "/custom/codex")
    #expect(RuntimeDiscovery.find(.codex, override: "/missing", path: "/shell", home: "/home", isExecutable: files.contains) == nil)
    #expect(RuntimeDiscovery.find(.codex, override: "relative", path: "/shell", home: "/home", isExecutable: files.contains) == nil)
    #expect(RuntimeDiscovery.find(.codex, override: "", path: "relative:/shell", home: "/home", isExecutable: files.contains) == "/shell/codex")
    #expect(RuntimeDiscovery.find(.codex, override: "", path: "", home: "/home", isExecutable: files.contains) == "/home/.local/bin/codex")
    #expect(RuntimeDiscovery.find(.pi, override: "", path: "/apps", home: "/home", isExecutable: files.contains) == "/apps/omp")
    #expect(RuntimeDiscovery.find(.agy, override: "", path: "", home: "/home", isExecutable: files.contains) == nil)
    for runtime in RuntimeKind.allCases where runtime != .local {
      #expect(RuntimeCapabilities.controlReason(runtime, available: false).contains("未找到本地 CLI"))
    }
    #expect(RuntimeCapabilities.controlReason(.claude, available: true).contains("--help"))
    #expect(RuntimeCapabilities.verification(.opencode).contains("OpenCode"))
    #expect(RuntimeCapabilities.verification(.agy).contains("Antigravity"))
    #expect(RuntimeCapabilities.controlReason(.opencode, available: true).contains("variant"))
    #expect(RuntimeCapabilities.controlReason(.agy, available: true).contains("thought_level"))
    #expect(RuntimeCapabilities.models([:]).isEmpty)
    #expect(RuntimeCapabilities.loginSummary(["requiresOpenaiAuth": true, "account": NSNull()]).contains("需要登录"))
  }

  @Test func missingRuntimeAndDirectoryOverrideOfferNoOptions() {
    let inspector = RuntimeInspector()
    inspector.refresh(runtime: .codex, override: "/nonexistent/grollia-fixture", directory: "/")
    #expect(inspector.binary == nil && inspector.models.isEmpty && !inspector.checking)
    #expect(inspector.status.contains("未找到 CLI"))
    #expect(RuntimeDiscovery.find(.codex, override: FileManager.default.temporaryDirectory.path) == nil)
    for runtime in [RuntimeKind.pi, .opencode, .agy, .claude] {
      inspector.refresh(runtime: runtime, override: "/nonexistent/grollia-fixture", directory: "/")
      #expect(inspector.models.isEmpty && inspector.binary == nil)
    }
  }

  @Test func cancellingMetadataDoesNotLeaveLoadingOrAcceptLateResults() async throws {
    let inspector = RuntimeInspector()
    // Local executable only; cancelled before any response can be consumed.
    inspector.refresh(runtime: .codex, override: "/bin/cat", directory: "/")
    inspector.cancel()
    #expect(!inspector.checking && inspector.status.contains("已取消"))
    inspector.reset()
    try await Task.sleep(for: .milliseconds(60))
    #expect(inspector.binary == nil && inspector.models.isEmpty)
    #expect(inspector.status.contains("设置已更改"))
  }

  @Test func switchingRuntimesDiscardsLateClaudeResults() async throws {
    let inspector = RuntimeInspector()
    inspector.refresh(runtime: .claude, override: "/bin/cat", directory: "/")
    inspector.refresh(runtime: .pi, override: "/nonexistent/grollia-fixture", directory: "/")
    try await Task.sleep(for: .milliseconds(60))
    #expect(inspector.binary == nil && inspector.claude == nil)
    #expect(inspector.configuredDefault == nil && inspector.modelChoices.isEmpty)
    #expect(inspector.status.contains("未找到 CLI"))
  }

  @Test func piSettingsMatchProviderAndModelTogether() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"{"defaultProvider":"second","defaultModel":"shared/id"}"#.write(
      to: directory.appending(path: "settings.json"), atomically: true, encoding: .utf8)
    let environment = ["PI_CODING_AGENT_DIR": directory.path]
    let configured = try #require(PiSelection.read(binary: "/bin/pi", environment: environment))
    let catalog = PiCatalogProbe.parse("""
      provider   model        context  max-out  thinking  images
      first      shared/id    1M       128K     yes       yes
      second     shared/id    1M       128K     no        yes
      """)
    #expect(catalog.first { $0.piSelection == configured }?.id == "second/shared/id")
    #expect(PiSelection.read(binary: "/bin/omp", environment: environment) == nil)
  }

  @Test func catalogChoicesAndSelectionsPersistWithoutInventedOptions() throws {
    let result: [String: Any] = ["data": [
      ["model": "fixture-model", "displayName": "Fixture", "supportedReasoningEfforts": [["reasoningEffort": "fixture-effort"]]],
      ["model": "hidden", "hidden": true], ["id": "not-a-turn-model"],
      ["model": "fixture-model"],
    ]]
    let models = RuntimeCapabilities.models(result)
    #expect(models.map(\.id) == ["fixture-model"])
    #expect(models[0].efforts == ["fixture-effort"])
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "choices.store")
    try writeSelection(models[0], at: url)
    let container = try Persistence.makeContainer(at: url)
    let agent = try #require(container.mainContext.fetch(FetchDescriptor<Agent>()).first)
    #expect(agent.model == "fixture-model" && agent.effort == "fixture-effort")
    let request = CodexProtocol.turnRequest(sessionID: "thread", prompt: "new", model: agent.model, effort: agent.effort)
    #expect(request["model"] as? String == agent.model)
    #expect(request["effort"] as? String == agent.effort)
  }
  private func writeSelection(_ model: RuntimeModel, at url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    agent.model = model.id; agent.effort = model.efforts[0]
    try container.mainContext.save()
  }

  @Test func metadataProbePagesAndNeverStartsChatOrApprovesPermissions() async throws {
    for scenario in ["default", "override", "missing", "legacy", "permission"] {
      let permission = scenario == "permission"
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      let executable = directory.appending(path: "fixture")
      let receipt = directory.appending(path: "methods")
      let script = """
        #!/usr/bin/python3
        import json,sys
        log=open(\(String(reflecting: receipt.path)), 'w', buffering=1)
        page=0
        for line in sys.stdin:
          obj=json.loads(line)
          method=obj.get('method','RESPONSE')
          log.write(method+'\\n')
          if method=='initialized': continue
          if method=='initialize': result={}
          elif method=='account/read': result={'requiresOpenaiAuth':False}
          elif method=='config/read':
            assert obj['params']['cwd']==\(String(reflecting: directory.path))
            scenario=\(String(reflecting: scenario))
            if scenario=='legacy':
              print(json.dumps({'id':obj['id'],'error':{'code':-32601}}),flush=True)
              continue
            result={'config':{'model':{'override':'fixture-1','missing':'absent'}.get(scenario)}}
          elif method=='model/list':
            if \(permission ? "True" : "False"):
              print(json.dumps({'id':'permission','method':'item/commandExecution/requestApproval','params':{}}),flush=True)
              continue
            page+=1
            result={'data':[{'model':'fixture-'+str(page),'displayName':'Fixture','isDefault':page==2,'supportedReasoningEfforts':[{'reasoningEffort':'high'}]}],'nextCursor':'next' if page==1 else None}
          else: raise Exception('unexpected method')
          print(json.dumps({'id':obj['id'],'result':result}),flush=True)
        """
      try script.write(to: executable, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
      let inspector = RuntimeInspector()
      inspector.refresh(runtime: .codex, override: executable.path, directory: directory.path)
      for _ in 0..<200 where inspector.checking { try await Task.sleep(for: .milliseconds(10)) }
      #expect(!inspector.checking)
      let methods = try String(contentsOf: receipt, encoding: .utf8)
      #expect(!methods.contains("thread/") && !methods.contains("turn/") && !methods.contains("RESPONSE"))
      if permission {
        #expect(inspector.models.isEmpty)
        #expect(inspector.status.contains("未发送任何批准"))
      } else {
        #expect(inspector.models.map(\.id) == ["fixture-1", "fixture-2"])
        let expected = scenario == "missing" ? nil : (scenario == "override" ? "fixture-1" : "fixture-2")
        #expect(inspector.configuredDefault?.id == expected)
        inspector.refresh(runtime: .codex, override: executable.path, directory: directory.path, force: false)
        #expect(!inspector.checking)
        #expect(inspector.configuredDefault?.id == expected)
        #expect(methods.components(separatedBy: "config/read").count == 2)
        #expect(methods.components(separatedBy: "model/list").count == 3)
      }
      inspector.reset()
      #expect(inspector.configuredDefault == nil)
      #expect(inspector.models.isEmpty && inspector.binary == nil)
    }
  }
}
