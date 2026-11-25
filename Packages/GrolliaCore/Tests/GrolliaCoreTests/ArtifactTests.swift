import Foundation
import SwiftData
import Testing

@testable import GrolliaCore

@MainActor struct ArtifactTests {
  @Test func piWorkerPublishesPagesAndAppsAndRejectsLinkedFiles() async throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: directory) }
    let runtime = directory.appending(path: "pi-fixture")
    try #"""
      #!/usr/bin/python3
      import json, pathlib, re, sys
      request = json.loads(sys.stdin.readline())
      output = pathlib.Path(re.search(r'Under `([^`]+)`', request['message']).group(1))
      page = output / 'Pages' / 'release-notes'
      page.mkdir()
      (page / 'index.html').write_text('<h1>Release notes</h1>')
      app = output / 'Apps' / 'score-counter'
      app.mkdir()
      (app / 'index.html').write_text('<script src="counter.js"></script>')
      (app / 'counter.js').write_text('let score = 0;')
      rejected = output / 'Apps' / 'linked-entry'
      rejected.mkdir()
      (rejected / 'index.html').symlink_to(page / 'index.html')
      print(json.dumps({'type':'message_update','assistantMessageEvent':{'type':'text_delta','delta':'Artifacts ready.'}}),flush=True)
      print('{"type":"agent_settled"}',flush=True)
      """#.write(to: runtime, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)

    let url = directory.appending(path: "Library.store")
    let artifactIDs: [UUID]
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let agent = Agent(name: "Pi", runtime: .pi)
      agent.defaultWorkdir = directory.path
      container.mainContext.insert(agent)
      let thread = try #require(store.homeThread(for: agent))
      thread.binaryPath = runtime.path
      #expect(store.teachTask(name: "Demo", prompt: "Build a page and app", dailyMinute: nil, in: thread))
      let task = try #require(thread.savedTasks.first)
      store.runTask(task.id, in: thread)
      let worker = try #require(thread.messages.first)
      let deadline = ContinuousClock.now + .seconds(8)
      while worker.isInFlightWorker && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
      }
      #expect(worker.run?.status == .completed)
      #expect(worker.artifacts.map(\.title) == ["release notes", "score counter"])
      #expect(worker.artifacts.map(\.kind) == [.page, .app])
      #expect(worker.hasRejectedArtifacts == true)
      artifactIDs = worker.artifacts.map(\.id)
      store.cancelAll()
    }

    let reopened = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: reopened.mainContext)
    let worker = try #require(reopened.mainContext.fetch(FetchDescriptor<Message>()).first)
    let app = try #require(worker.artifacts.first { $0.kind == .app })
    let library = try #require(store.artifactStore)
    #expect(worker.artifacts.map(\.id) == artifactIDs)
    #expect(try String(contentsOf: library.directory(for: app).appending(path: "counter.js"),
      encoding: .utf8) == "let score = 0;")
    let pending = library.root.appending(path: ".pending")
    #expect(try manager.contentsOfDirectory(atPath: pending.path).isEmpty)
  }
}
