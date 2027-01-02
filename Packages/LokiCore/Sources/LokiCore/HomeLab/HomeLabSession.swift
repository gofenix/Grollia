import Foundation

extension SessionStore {
  public func homeLabThread(_ id: UUID) -> ChatThread? {
    guard let thread = fetchThread(id), thread.kind == .direct, !thread.archived,
      thread.agent?.enabled == true
    else { return nil }
    return thread
  }

  /// A busy CLI may persist an input before it starts its reply. Correlate by
  /// message identity so another turn or a background worker cannot answer it.
  public func homeLabSend(_ text: String, in thread: ChatThread,
    whileConnected: @MainActor () -> Bool
  ) async -> Message? {
    let input = UUID(), reply = UUID()
    guard send(text, in: thread, preservingDraft: true, userMessageID: input, assistantMessageID: reply)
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
    return send(request.text, in: thread, preservingDraft: true, userMessageID: input, assistantMessageID: UUID())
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
