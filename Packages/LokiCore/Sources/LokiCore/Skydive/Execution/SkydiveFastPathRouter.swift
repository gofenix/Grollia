import Foundation

public enum SkydiveFastPathMatch: Sendable, Equatable {
  case preempt(PreemptReason)
  case resume
  case desktopCommand(DesktopCommand)
  case toggleMute(Bool)
  case setControlMode(SkydiveControlMode)
}

/// Bind a router to the observation that produced the transcript. Matching never dispatches input.
public struct SkydiveFastPathRouter: Sendable {
  private let generation: UInt64
  private let observationID: UInt64

  public init(generation: UInt64 = 1, observationID: UInt64 = 0) {
    self.generation = generation
    self.observationID = observationID
  }

  public static func match(transcript: String, isPartial: Bool = false) -> SkydiveFastPathMatch? {
    Self().match(transcript: transcript, isPartial: isPartial)
  }

  private static let aliases = [
    "浏览器": "Safari", "safari": "Safari", "终端": "Terminal", "terminal": "Terminal",
    "访达": "Finder", "finder": "Finder", "备忘录": "Notes", "notes": "Notes",
    "设置": "System Settings", "系统设置": "System Settings", "system settings": "System Settings",
    "微信": "WeChat", "wechat": "WeChat", "飞书": "Lark", "lark": "Lark",
    "邮件": "Mail", "mail": "Mail", "日历": "Calendar", "calendar": "Calendar",
    "音乐": "Music", "music": "Music", "xcode": "Xcode", "chrome": "Google Chrome",
    "google chrome": "Google Chrome", "谷歌浏览器": "Google Chrome", "cursor": "Cursor",
    "slack": "Slack", "vs code": "Visual Studio Code", "vscode": "Visual Studio Code",
    "visual studio code": "Visual Studio Code", "calculator": "Calculator", "计算器": "Calculator",
    "preview": "Preview", "预览": "Preview", "textedit": "TextEdit", "messages": "Messages",
  ]

  public func match(transcript: String, isPartial: Bool = false) -> SkydiveFastPathMatch? {
    guard transcript.utf8.prefix(257).count <= 256 else { return nil }
    let phrase = transcript.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "。！？.!?"))
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if ["停", "别动", "stop"].contains(phrase) { return .preempt(.explicitStop) }
    guard !isPartial else { return nil }
    func keys(_ names: String...) -> SkydiveFastPathMatch {
      .desktopCommand(.init(generation: generation, observationID: observationID, kind: .keyCombo, keyCombo: names))
    }
    func scroll(_ delta: Double) -> SkydiveFastPathMatch {
      .desktopCommand(.init(generation: generation, observationID: observationID, kind: .pointerScroll,
        scrollDeltaY: delta))
    }
    switch phrase {
    case "停止", "急停", "halt": return .preempt(.explicitStop)
    case "继续", "恢复", "resume", "continue": return .resume
    case "静音", "mute": return .toggleMute(true)
    case "取消静音", "unmute": return .toggleMute(false)
    case "切换后台模式", "别动我鼠标", "background mode": return .setControlMode(.backgroundOnly)
    case "仅指导模式", "只指给我看", "guide mode": return .setControlMode(.guideOnly)
    case "全权模式", "帮我操作", "full control": return .setControlMode(.fullControl)
    case "返回", "后退", "go back": return keys("cmd", "[")
    case "刷新", "refresh": return keys("cmd", "r")
    case "撤销", "undo": return keys("cmd", "z")
    case "下一个标签", "next tab": return keys("ctrl", "tab")
    case "上一个标签", "previous tab": return keys("ctrl", "shift", "tab")
    case "往下滚", "向下翻", "往下滑", "向下滚", "scroll down": return scroll(-480)
    case "往上滚", "向上翻", "往上滑", "向上滚", "scroll up": return scroll(480)
    case "多滚一点", "往下多滚一点", "往下滚多一点", "scroll down more": return scroll(-1200)
    case "往上多滚一点", "往上滚多一点", "scroll up more": return scroll(1200)
    case "到底", "滚到底", "往下滚到底", "scroll to bottom": return scroll(-10000)
    case "到顶", "滚到顶", "往上滚到顶", "scroll to top": return scroll(10000)
    default: break
    }
    // Match the entire app name. Unknown names and compound instructions go to planning.
    for prefix in ["打开", "切到", "切换到", "回到", "open ", "switch to "] where phrase.hasPrefix(prefix) {
      let name = phrase.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
      guard let app = Self.aliases[name] else { return nil }
      return .desktopCommand(.init(generation: generation, observationID: observationID, kind: .openApp, appName: app))
    }
    return nil
  }
}
