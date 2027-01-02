import CryptoKit
import Foundation

public enum MacSafetyGuard {
  public enum Decision: Sendable { case allow, confirm, block }
  public struct Assessment: Sendable {
    public let decision: Decision
    public let category: DesktopRiskCategory
    public let amountOrRecipient: String?
  }

  public static func classify(_ command: DesktopCommand, context: DesktopTargetContext?) -> Assessment {
    let fields = [
      context?.label, context?.containerContext, command.expectedLabel, command.text,
      command.appName, command.summary, command.declaredRisk, command.keyCombo?.joined(separator: " "),
    ]
    let text = fields.compactMap { $0 }.joined(separator: "\n").precomposedStringWithCompatibilityMapping.lowercased()
    func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    if matches("密码|验证码|允许授权|password|passcode|otp|sudo|keychain|security|securetextfield") {
      return Assessment(decision: .block, category: .security, amountOrRecipient: nil)
    }
    if matches("支付|转账|付款|购买|确认订单|pay|checkout|transfer|purchase|money") {
      let range = text.range(
        of:
          #"(?:[¥$€£]|usd|cny|rmb)\s*[\d,.]+|[\d,.]+\s*(?:元|美元|usd|cny)|(?:收款人|转给|recipient|to\b)[:：\s]*[^\n,，]{1,48}"#,
        options: .regularExpression)
      return Assessment(decision: .confirm, category: .money, amountOrRecipient: range.map { String(text[$0]) })
    }
    if matches("删除|清空|移除|格式化|delete|remove|erase|trash") {
      return Assessment(decision: .confirm, category: .delete, amountOrRecipient: nil)
    }
    if matches("发送|发布|提交|send|post|publish|submit|return|enter") {
      return Assessment(decision: .confirm, category: .send, amountOrRecipient: nil)
    }
    return Assessment(decision: .allow, category: .none, amountOrRecipient: nil)
  }

  public static func targetFingerprint(_ context: DesktopTargetContext) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let data = try? encoder.encode(context) else { return "" }
    return Data(SHA256.hash(data: data)).base64EncodedString()
  }

  public static func verifyStillMatches(
    pending: PendingDesktopConfirmation, currentLabel: String,
    currentFingerprint: String
  ) -> Bool {
    pending.expiresAt > Date() && pending.targetLabel == currentLabel && !currentFingerprint.isEmpty
      && pending.targetFingerprint == currentFingerprint
  }
}
