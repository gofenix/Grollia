import Foundation

extension SkydiveCoordinator {
  static let tools: [DuplexToolDefinition] = {
    func tool(_ name: String, _ description: String, _ required: [String] = [], _ optional: [String] = []) -> DuplexToolDefinition {
      var properties: JSONMap = [:]
      for key in required + optional {
        switch key {
        case "generation", "observationID", "afterSeconds", "expectedRevision": properties[key] = ["type":"integer"]
        case "pointX", "pointY", "scrollDeltaY": properties[key] = ["type":"number"]
        case "targetBounds", "keyCombo": properties[key] = ["type":"array","items":["type":key == "keyCombo" ? "string":"number"]]
        default: properties[key] = ["type":"string"]
        }
      }
      let schema = try! jsonString(["type":"object","properties":properties,"required":required])
      return .init(name: name, description: description, parametersJSON: schema)
    }
    return [
      tool("desktop_observe", "Inspect current Mac desktop and get generation and observationID"),
      tool("desktop_act", "One action: axClick, axFocus, axSetText, axScroll, pointerClick, pointerDoubleClick, pointerRightClick, pointerScroll, typeText, keyCombo or openApp",
        ["generation","observationID","kind"], ["actionID","nodeID","expectedLabel","targetBounds","pointX","pointY","text","keyCombo","scrollDeltaY","appName","declaredRisk","summary"]),
      tool("desktop_hold", "Stop actions until the user explicitly resumes"),
      tool("job_start", "Start a background Pi job", ["goal"], ["priority"]),
      tool("job_list", "List this conversation's jobs"),
      tool("job_steer", "Correct a job", ["id","note"], ["expectedRevision"]),
      tool("job_pause", "Pause a job", ["id"], ["reason","expectedRevision"]),
      tool("job_cancel", "Cancel a job", ["id"], ["expectedRevision"]),
      tool("watch_source", "Watch git or github releases", ["source","locator"], ["jobID","criteria"]),
      tool("set_reminder", "Remind after a delay", ["afterSeconds","note"], ["jobID"])
    ]
  }()

  func dispatch(_ name: String, _ input: String) async -> String {
    do {
      guard store.skydiveThreadID == owner.threadID, phase != .humanHeld, phase != .softHeld,
        store.fetchThread(owner.threadID)?.agent?.runtime == .pi else { throw VoiceError.disconnected }
      var args = try parseMap(input)
      func text(_ key: String) throws -> String {
        guard let value = args[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw VoiceError.invalidPayload }
        return value
      }
      func uuid(_ key: String) throws -> UUID {
        guard let value = UUID(uuidString: try text(key)) else { throw VoiceError.invalidPayload }
        return value
      }
      let revision = args["expectedRevision"] as? Int
      let job = args["jobID"] == nil ? nil : try uuid("jobID")
      let action: BotControlAction
      switch name {
      case "desktop_observe": action = .desktop(.observe)
      case "desktop_act":
        if args["actionID"] == nil { args["actionID"] = UUID().uuidString }
        let command = try JSONDecoder().decode(DesktopCommand.self, from: JSONSerialization.data(withJSONObject: args))
        action = .desktop(.act(command))
      case "desktop_hold": action = .desktop(.hold(reason: PreemptReason.humanClickOrKey.rawValue))
      case "job_start": action = .jobStart(goal: try text("goal"), priority: args["priority"] as? String)
      case "job_list": action = .jobList
      case "job_steer": action = .jobSteer(id: try uuid("id"), note: try text("note"), expectedRevision: revision)
      case "job_pause": action = .jobPause(id: try uuid("id"), reason: args["reason"] as? String, expectedRevision: revision)
      case "job_cancel": action = .jobCancel(id: try uuid("id"), expectedRevision: revision)
      case "watch_source":
        let source = try text("source")
        guard ["git","localgit","github","githubreleases"].contains(source.lowercased()) else { throw VoiceError.invalidPayload }
        action = .watch(source: source, locator: try text("locator"), jobID: job, criteria: args["criteria"] as? String)
      case "set_reminder":
        guard let seconds = args["afterSeconds"] as? Int, seconds > 0 else { throw VoiceError.invalidPayload }
        action = .remind(afterSeconds: seconds, note: try text("note"), jobID: job)
      default: throw VoiceError.invalidPayload
      }
      let result: BotControlResponse
      if case .desktop(let command) = action {
        result = await arbiter.control(command, observe: store.desktopObserveHandler)
        if result.ok { return result.output }
      } else {
        result = await store.handleControl(action, owner: owner)
      }
      return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    } catch { return #"{"error":"Invalid tool arguments or session unavailable"}"# }
  }
}
