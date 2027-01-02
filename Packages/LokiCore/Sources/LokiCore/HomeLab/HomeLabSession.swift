import Foundation
import SwiftData

extension SessionStore {
  public func homeLabBots(sharedThreads: [String: Bool]) -> [HomeLabBot] {
    guard let threads = try? context.fetch(FetchDescriptor<ChatThread>()) else { return [] }
    let hidden = Set(threads.compactMap { thread -> UUID? in
      guard let runtime = thread.agent?.runtime, runtime == .claude || runtime == .codex else { return nil }
      return thread.id
    })
    return homeLabBots().filter { !hidden.contains($0.id) || sharedThreads[$0.id.uuidString] == $0.local }
  }

  public func homeLabThread(_ id: UUID) -> ChatThread? {
    guard let thread = fetchThread(id), thread.kind == .direct, !thread.archived,
      thread.agent?.enabled == true
    else { return nil }
    return thread
  }

  /// A busy CLI may persist an input before it starts its reply. Correlate by
  /// message identity so another turn or a background worker cannot answer it.
  public func homeLabSend(_ text: String, in thread: ChatThread,
    attachments: [HomeLabAttachment]? = nil, whileConnected: @MainActor () -> Bool
  ) async -> Message? {
    let input = UUID(), reply = UUID()
    guard let files = try? HomeLabAttachment.stage(attachments),
      send(text, in: thread, attachments: files, preservingDraft: true, userMessageID: input, assistantMessageID: reply)
    else { return nil }
    while whileConnected() && !Task.isCancelled && !thread.archived {
      if let response = thread.messages.first(where: {
        $0.id == reply || ($0.role == .assistant && !$0.isWorkerTask && $0.sourceMessageIDs?.contains(input) == true)
      }) { return response }
      guard thread.messages.first(where: { $0.id == input })?.delivery == .pending else { return nil }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return nil
  }

  /// The phone's durable request ID is the authoritative message ID.
  @discardableResult public func homeLabAccept(_ request: HomeLabChatRequest, in thread: ChatThread) -> Bool {
    guard let input = UUID(uuidString: request.requestID),
          homeLabThread(thread.id) != nil,
          request.threadID.flatMap(UUID.init(uuidString:)) == thread.id,
          request.local == nil || request.local == (thread.agent?.runtime == .local) else { return false }
    if let previous = fetchMessage(input) {
      return previous.thread?.id == thread.id && previous.role == .user &&
        previous.isLocalChat == (thread.agent?.runtime == .local)
    }
    guard let files = try? HomeLabAttachment.stage(request.attachments) else { return false }
    return send(request.text, in: thread, attachments: files, preservingDraft: true, userMessageID: input, assistantMessageID: UUID())
  }

  @discardableResult public func homeLabControl(_ command: HomeLabJobControl, in thread: ChatThread) -> Bool {
    guard let raw = command.requestID, let rid = UUID(uuidString: raw),
      command.threadID.flatMap(UUID.init(uuidString:)) == thread.id,
      homeLabThread(thread.id) != nil, thread.agent?.runtime != .local, command.local != true else { return false }
    let text = command.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let scope = thread.id.uuidString
    if delegationInboxItem(dedupeKey: "mobile|\(scope)|\(rid)") != nil { return true }
    let job = command.jobID.flatMap(UUID.init(uuidString:)).flatMap { delegationTask(id: $0) }
    guard let kind = DelegationCommandKind(rawValue: command.action.rawValue),
      command.action == .start ? !text.isEmpty : job?.threadID == thread.id else { return false }
    // Commit the receipt with the same save as the command, before a worker can launch.
    let receipt = DelegationInbox(kind: .command, source: "mobile", scope: scope,
      externalEventID: rid.uuidString, threadID: thread.id, taskID: job?.id,
      sequence: nextInboxSequence(scope: scope), payload: command.action.rawValue)
    receipt.status = .consumed
    context.insert(receipt)
    let result = applyDelegationCommand(.init(
      kind: kind, taskID: job?.id,
      expectedRevision: job?.revision, threadID: thread.id,
      prompt: command.action == .start ? text : nil, note: command.text))
    if !result.accepted, receipt.modelContext != nil { context.delete(receipt) }
    return result.accepted
  }
}

extension HomeLabAttachment {
  static func stage(_ items: [Self]?, root: URL = HomeLabConfig.root) throws -> [AttachmentStore.Pending] {
    guard let items, !items.isEmpty else { return [] }
    guard items.count <= 4, items.reduce(0, { $0 + $1.dataBase64.utf8.count }) <= 2_500_000
    else { throw HomeLabError.invalidResponse }
    let incoming = root.appending(path: "incoming")
    let fm = FileManager.default
    try fm.createDirectory(at: incoming, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try incoming.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
    else { throw HomeLabError.invalidResponse }
    let directory = incoming.appending(path: UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: directory) }
    return try items.enumerated().map { index, item in
      let name = item.name
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        name.utf8.count <= 255, name != ".", name != "..",
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\").union(.controlCharacters)) == nil,
        item.mime.utf8.count <= 255, item.mime.wholeMatch(of: #/(image|audio|text)/[^\s/]+/#) != nil,
        let bytes = Data(base64Encoded: item.dataBase64), !bytes.isEmpty
      else { throw HomeLabError.invalidResponse }
      let file = directory.appending(path: "\(index)-payload")
      try bytes.write(to: file, options: .withoutOverwriting)
      return AttachmentStore.Pending(filename: name, mimeType: item.mime, data: try Data(contentsOf: file))
    }
  }
}
