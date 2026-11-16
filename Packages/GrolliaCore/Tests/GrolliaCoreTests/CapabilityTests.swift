import Foundation
import SwiftData
import Testing
@testable import GrolliaCore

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
    for runtime in RuntimeKind.allCases {
      #expect(RuntimeCapabilities.controlReason(runtime, available: false).contains("unavailable"))
    }
    #expect(RuntimeCapabilities.controlReason(.claude, available: true).contains("does not expose"))
    #expect(RuntimeCapabilities.verification(.agy).contains("unverified"))
    #expect(RuntimeCapabilities.models([:]).isEmpty)
    #expect(RuntimeCapabilities.loginSummary(["requiresOpenaiAuth": true, "account": NSNull()]).contains("Login required"))
  }

  @Test func missingRuntimeAndDirectoryOverrideOfferNoOptions() {
    let inspector = RuntimeInspector()
    inspector.refresh(runtime: .codex, override: "/nonexistent/grollia-fixture", directory: "/")
    #expect(inspector.binary == nil && inspector.models.isEmpty && !inspector.checking)
    #expect(inspector.status.contains("not found"))
    #expect(RuntimeDiscovery.find(.codex, override: FileManager.default.temporaryDirectory.path) == nil)
    for runtime in [RuntimeKind.pi, .agy, .claude] {
      inspector.refresh(runtime: runtime, override: "/nonexistent/grollia-fixture", directory: "/")
      #expect(inspector.models.isEmpty && inspector.binary == nil)
    }
  }

  @Test func cancellingMetadataDoesNotLeaveLoadingOrAcceptLateResults() async throws {
    let inspector = RuntimeInspector()
    // Local executable only; cancelled before any response can be consumed.
    inspector.refresh(runtime: .codex, override: "/bin/cat", directory: "/")
    inspector.cancel()
    #expect(!inspector.checking && inspector.status.contains("cancelled"))
    inspector.reset()
    try await Task.sleep(for: .milliseconds(60))
    #expect(inspector.binary == nil && inspector.models.isEmpty)
    #expect(inspector.status.contains("Settings changed"))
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
    for permission in [false, true] {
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
          elif method=='model/list':
            if \(permission ? "True" : "False"):
              print(json.dumps({'id':'permission','method':'item/commandExecution/requestApproval','params':{}}),flush=True)
              continue
            page+=1
            result={'data':[{'model':'fixture-'+str(page),'displayName':'Fixture','supportedReasoningEfforts':[{'reasoningEffort':'high'}]}],'nextCursor':'next' if page==1 else None}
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
        #expect(inspector.status.contains("No approval was sent"))
      } else {
        #expect(inspector.models.map(\.id) == ["fixture-1", "fixture-2"])
        #expect(methods.components(separatedBy: "model/list").count == 3)
      }
      inspector.reset()
      #expect(inspector.models.isEmpty && inspector.binary == nil)
    }
  }
}
