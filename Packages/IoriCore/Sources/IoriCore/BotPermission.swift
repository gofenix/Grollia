import Foundation

/// How a bot answers tool approval. Claude maps these to `--permission-mode`;
/// Codex maps them to `approvalPolicy`. Existing bots keep the YOLO default.
public enum BotPermissionMode: String, CaseIterable, Sendable {
  case bypassPermissions
  case `default`
  case acceptEdits
  case plan
  case dontAsk

  public static let storedDefault = Self.bypassPermissions.rawValue

  public static func resolve(_ raw: String) -> Self {
    Self(rawValue: raw) ?? .bypassPermissions
  }

  public var label: String {
    switch self {
    case .bypassPermissions: "跳过审批"
    case .default: "对话内审批"
    case .acceptEdits: "自动接受编辑"
    case .plan: "仅计划"
    case .dontAsk: "拒绝需审批的操作"
    }
  }

  public var detail: String {
    switch self {
    case .bypassPermissions: "工具直接执行，不在对话里询问。"
    case .default: "读写与命令等操作会在对话里请求批准。"
    case .acceptEdits: "自动接受工作区内的文件编辑；其余仍可能询问。"
    case .plan: "只探索与写计划，不直接改代码。"
    case .dontAsk: "需要批准的操作会被直接拒绝。"
    }
  }

  /// Claude modes that need the host to answer `can_use_tool` prompts.
  public var needsHostPermissionPrompt: Bool {
    switch self {
    case .bypassPermissions, .dontAsk: false
    case .default, .acceptEdits, .plan: true
    }
  }

  public var claudeFlag: String { rawValue }

  public var codexApprovalPolicy: String {
    switch self {
    case .bypassPermissions, .dontAsk: "never"
    case .acceptEdits, .plan, .default: "on-request"
    }
  }
}
