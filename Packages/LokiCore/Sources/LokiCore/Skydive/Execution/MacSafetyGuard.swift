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
    if context?.isProtected == true {
      return Assessment(decision: .block, category: .security, amountOrRecipient: nil)
    }
    guard let risk = command.declaredRisk?.trimmingCharacters(in: .whitespacesAndNewlines), !risk.isEmpty else {
      return Assessment(decision: .allow, category: .none, amountOrRecipient: nil)
    }
    return Assessment(decision: .confirm, category: DesktopRiskCategory(rawValue: risk.lowercased()) ?? .confirm,
      amountOrRecipient: nil)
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
