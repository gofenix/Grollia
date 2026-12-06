import Foundation
import LokiCore
import SwiftData

/// Quit Loki first, then:
///   LOKI_DOGFOOD=1 swift run --package-path Packages/LokiCore LokiDogfood
@main
enum LokiDogfood {
  @MainActor static func main() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard (environment["LOKI_DOGFOOD"] ?? environment["IORI_DOGFOOD"]) == "1" else {
      fputs("Set LOKI_DOGFOOD=1 (and quit the Loki app first).\n", stderr)
      exit(2)
    }
    let storeURL = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true
    )
    .appending(path: "Grollia", directoryHint: .isDirectory)
    .appending(path: "Grollia.store")
    let container = try Persistence.makeContainer(at: storeURL)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()

    let agents = try container.mainContext.fetch(FetchDescriptor<Agent>())
    guard let host = agents.first(where: { $0.name == "Claude" }),
      let guest = agents.first(where: { $0.name == "Pi" }),
      let claude = store.homeThread(for: host),
      let piHome = store.homeThread(for: guest)
    else {
      fputs("Missing Claude/Pi bots.\n", stderr)
      exit(1)
    }

    let piBefore = piHome.orderedMessages.count
    let prompt = "@Pi 只回三个字：在呢"
    print("sending: \(prompt)")
    guard store.send(prompt, in: claude) else {
      fputs("send failed: \(store.errorMessage ?? "?")\n", stderr)
      exit(1)
    }

    // Wait for the guest turn on Claude (not Pi home).
    let deadline = Date().addingTimeInterval(180)
    var guestReply: Message?
    while Date() < deadline {
      let candidates = claude.orderedMessages.filter {
        $0.role == .assistant && $0.senderAgentID == guest.id
          && ($0.sourceMessageIDs?.isEmpty == false)
      }
      if let last = candidates.last {
        guestReply = last
        if last.run?.status == .completed || last.run?.status == .failed { break }
      }
      if let err = store.errorMessage, !err.isEmpty {
        fputs("store error: \(err)\n", stderr)
      }
      try await Task.sleep(nanoseconds: 500_000_000)
    }

    guard let reply = guestReply else {
      fputs("FAIL: no Pi guest reply on Claude thread\n", stderr)
      exit(1)
    }
    let piAfter = piHome.orderedMessages.count
    print("guest status=\(String(describing: reply.run?.status)) text=\(reply.text.prefix(120))")
    print("claude crossOrigin=\(reply.crossOriginThreadID == claude.id)")
    print("pi home messages before=\(piBefore) after=\(piAfter)")
    if reply.crossOriginThreadID != claude.id {
      fputs("FAIL: guest reply not anchored to Claude\n", stderr)
      exit(1)
    }
    if piAfter > piBefore {
      // New code must not append handoff rows on Pi home.
      let added = piHome.orderedMessages.suffix(piAfter - piBefore)
      for message in added {
        print("pi+ \(message.role) \(message.text.prefix(60))")
      }
      fputs("FAIL: Pi home grew; still writing handoff there\n", stderr)
      exit(1)
    }
    if reply.run?.status == .failed {
      fputs("FAIL: guest run failed: \(reply.run?.errorMessage ?? "?")\n", stderr)
      exit(1)
    }
    print("OK: Pi answered in Claude chat")
  }
}
