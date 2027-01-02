import SwiftUI

struct SkydiveConfirmCard: View {
  let request: SkydiveConfirmRequest
  var onApprove: () -> Void
  var onReject: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var didExpire = false

  var body: some View {
    SwiftUI.TimelineView(.periodic(from: .now, by: reduceMotion ? 1 : 0.2)) { timeline in
      let remaining = max(0, request.expiresAt.timeIntervalSince(timeline.date))
      card(remaining: remaining)
        .onChange(of: remaining <= 0) { _, expired in
          guard expired, !didExpire else { return }
          didExpire = true
          onReject()
        }
    }
    .onAppear {
      if request.expiresAt.timeIntervalSinceNow <= 0, !didExpire {
        didExpire = true
        onReject()
      }
    }
  }

  private func card(remaining: TimeInterval) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Text(request.resolvedRiskTitle)
          .font(Theme.Typography.micro)
          .foregroundStyle(badgeForeground)
          .padding(.horizontal, 7).padding(.vertical, 3)
          .background(badgeForeground.opacity(0.12), in: Capsule())
        Spacer(minLength: 0)
        Text(countdownLabel(remaining))
          .font(Theme.Typography.micro).monospacedDigit()
          .foregroundStyle(remaining <= 5 ? Theme.Palette.danger : Theme.Palette.textTertiary)
      }

      if !request.targetLabel.isEmpty {
        labeled("目标", request.targetLabel)
      }

      if let amount = request.amountOrRecipient?.trimmingCharacters(in: .whitespacesAndNewlines),
        !amount.isEmpty
      {
        Text(amount)
          .font(Theme.Typography.h3)
          .foregroundStyle(Theme.Palette.textPrimary)
          .padding(.horizontal, 10).padding(.vertical, 7)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow, style: .continuous))
          .gHairlineBorder(Theme.Metrics.radiusRow, color: Theme.Palette.hairlineStrong)
          .accessibilityLabel("金额或对象 \(amount)")
      }

      if !request.summary.isEmpty {
        Text(request.summary)
          .font(Theme.Typography.body)
          .foregroundStyle(Theme.Palette.textPrimary)
          .fixedSize(horizontal: false, vertical: true)
      }

      Text("确认后将重新核对当前界面元素，若页面已变化将自动取消")
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .fixedSize(horizontal: false, vertical: true)

      HStack(spacing: 8) {
        Button("取消（安全）") {
          Theme.Haptics.tap()
          onReject()
        }
        .buttonStyle(PrimaryButtonStyle(compact: true))
        .keyboardShortcut(.cancelAction)
        .accessibilityHint("默认操作，不执行敏感步骤")

        Spacer(minLength: 0)

        Button("确认执行") {
          Theme.Haptics.tap()
          onApprove()
        }
        .buttonStyle(PressableButtonStyle())
        .font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .gHairlineBorder(8)
        .accessibilityHint("仅在核对无误后确认")
      }
    }
    .padding(12)
    .frame(maxWidth: 420, alignment: .leading)
    .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous))
    .gHairlineBorder(Theme.Metrics.radiusCard, color: Theme.Palette.hairlineStrong)
    .shadow(color: Theme.Palette.menuShadowAmbient, radius: 16, y: 8)
    .shadow(color: Theme.Palette.menuShadowContact, radius: 2, y: 1)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("敏感操作确认")
  }

  private func labeled(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
      Text(value).font(Theme.Typography.byline).foregroundStyle(Theme.Palette.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var badgeForeground: Color {
    switch request.riskCategory {
    case .money, .delete: Theme.Palette.danger
    case .send: Theme.Palette.warning
    case .security: Theme.Palette.textPrimary
    }
  }

  private func countdownLabel(_ remaining: TimeInterval) -> String {
    let seconds = Int(remaining.rounded(.up))
    return seconds <= 0 ? "已过期" : "还剩 \(seconds) 秒"
  }
}
