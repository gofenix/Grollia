import Foundation
import IoriCore
import SwiftUI

/// One template, read as a short brief rather than a product page: what it will
/// do first, what only the owner can set up, what it carries, and how it talks.
struct BotTemplateDetail: View {
  let template: BotTemplate
  let onUse: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      Hairline()
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          block("它会先做什么") {
            Text(template.firstChat)
              .font(Theme.Typography.body)
              .lineSpacing(Theme.Typography.bodyLineSpacing)
              .foregroundStyle(Theme.Palette.textPrimary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let needsSetup = template.needsSetup, !needsSetup.isEmpty {
            block("需要你配置") {
              Text(needsSetup)
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .gSurface(Theme.Metrics.radiusBlock)
            }
          }
          block("默认配置") {
            VStack(spacing: 8) {
              attribute("巡视", lookAroundLabel)
              attribute("记忆整理", tidyLabel)
              attribute("计划", planLabel)
              attribute("连接器", "需手动连接")
            }
          }
          block("示例输出") {
            VStack(spacing: 8) {
              ForEach(Array(template.examples.prefix(2).enumerated()), id: \.offset) { _, sample in
                Text(clipped(sample))
                  .font(Theme.Typography.body)
                  .lineSpacing(Theme.Typography.bodyLineSpacing)
                  .foregroundStyle(Theme.Palette.textPrimary)
                  .fixedSize(horizontal: false, vertical: true)
                  .padding(12)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .gSurface(Theme.Metrics.radiusBlock)
              }
            }
          }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .background(Theme.Palette.canvas)
  }

  private var header: some View {
    HStack(spacing: 12) {
      AvatarView(style: template.mark, size: 44)
      VStack(alignment: .leading, spacing: 3) {
        Text(template.name).font(Theme.Typography.h2)
          .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
        Text(template.line).font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
      }
      Spacer(minLength: 12)
      Button("用这个模板创建", action: onUse)
        .font(Theme.Typography.metaMedium)
        .buttonStyle(.borderedProminent)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
  }

  private func block<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
      content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func attribute(_ title: String, _ value: String) -> some View {
    HStack(spacing: 8) {
      Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
      Spacer(minLength: 8)
      Text(value).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
    }
  }

  /// The switches stay off until the owner turns them on, so the cadence is what
  /// the template carries and the default is said out loud.
  private var lookAroundLabel: String {
    guard let look = template.lookAround else { return "关" }
    return "\(cadence(look.every)) · 默认关"
  }

  private var tidyLabel: String {
    guard let tidy = template.tidy else { return "关" }
    return (tidy.every == "week" ? "每周" : "每晚") + " · 默认关"
  }

  private var planLabel: String {
    guard !template.tasks.isEmpty else { return "无" }
    return template.tasks.compactMap { task -> String? in
      guard let minute = task.dailyMinute else { return task.name }
      return "每天 " + String(format: "%02d:%02d", minute / 60, minute % 60)
    }.joined(separator: "、")
  }

  private func cadence(_ stored: String) -> String {
    switch stored {
    case "2h": return "每 2 小时"
    case "twice": return "每天两次"
    case "morning": return "每天早上"
    default: return "每 4 小时"
    }
  }

  private func clipped(_ text: String) -> String {
    text.count <= 120 ? text : String(text.prefix(120)) + "…"
  }
}

extension BotTemplate {
  /// A template that names no mark still gets the same stable one a bot with
  /// this name would have, so the gallery never shows an empty slot.
  var mark: AvatarStyle {
    if let avatar { return AvatarStyle(shape: avatar.shape, color: avatar.color) }
    return AvatarStyle.resolve(name: name, shape: "", color: "")
  }
}
