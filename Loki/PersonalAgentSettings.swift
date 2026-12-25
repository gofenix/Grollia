import LokiCore
import SwiftUI

enum PersonalAgentSettingsTab: String, CaseIterable, Identifiable {
  case subscriptions, memory, skills
  var id: String { rawValue }
  var title: String {
    switch self {
    case .subscriptions: "订阅"
    case .memory: "记忆"
    case .skills: "技能"
    }
  }
}

struct PersonalAgentSettingsSheet: View {
  let agentID: UUID
  let threadID: UUID
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @State private var tab: PersonalAgentSettingsTab

  init(
    agentID: UUID, threadID: UUID, store: SessionStore,
    initialTab: PersonalAgentSettingsTab = .subscriptions
  ) {
    self.agentID = agentID
    self.threadID = threadID
    self.store = store
    _tab = State(initialValue: initialTab)
  }
  @State private var snapshot: PersonalAgentSettingsSnapshot?
  @State private var wikiQuery = ""
  @State private var adding = false
  @State private var addKind: SubscriptionSourceKind = .localGit
  @State private var addLocator = ""
  @State private var addImpact = ""
  @State private var wikiKey = ""
  @State private var wikiValue = ""
  @State private var wikiScope: WikiScopeKind = .bot
  @State private var skillName = ""
  @State private var skillInstruction = ""
  @State private var skillMethod = ""
  @State private var correctingID: UUID?
  @State private var correction = ""
  @State private var verifying: SkillVerifyTarget?
  @State private var verificationRunID: UUID?
  @State private var versioningSkillID: UUID?
  @State private var statusMessage: String?

  private struct SkillVerifyTarget: Identifiable {
    var skillID: UUID
    var version: Int
    var id: String { "\(skillID.uuidString)-\(version)" }
  }

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 12) {
        Picker("分区", selection: $tab) {
          ForEach(PersonalAgentSettingsTab.allCases) { item in
            Text(item.title).tag(item)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        if adding { addForm }
        if let statusMessage {
          Text(statusMessage).font(.system(size: 13, weight: .regular))
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        if let error = store.errorMessage, !error.isEmpty {
          Text(error).font(.system(size: 13, weight: .regular))
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        Form {
          switch tab {
          case .subscriptions: subscriptionsForm
          case .memory: memoryForm
          case .skills: skillsForm
          }
        }
        .formStyle(.grouped)
      }
      .padding(20)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Theme.Palette.canvas)
      .font(.system(size: 13, weight: .regular))
      .foregroundStyle(Theme.Palette.textPrimary)
      .navigationTitle("订阅与资料库")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
          Button("添加") { beginAdd() }
            .disabled(snapshot?.archived == true)
        }
      }
    }
    .frame(width: 580, height: 580)
    .onAppear { reload() }
    .onChange(of: tab) { _, _ in
      adding = false
      statusMessage = nil
    }
    .onChange(of: wikiQuery) { _, _ in reload() }
  }

  @ViewBuilder private var subscriptionsForm: some View {
    if snapshot?.initiative.subscriptionsAvailable != true {
      Section {
        Text("订阅存储尚未接入。").foregroundStyle(Theme.Palette.textSecondary)
      }
    } else {
      Section {
        Picker("主动策略", selection: modeBinding) {
          Text("观察").tag(InitiativeMode.observe)
          Text("自动").tag(InitiativeMode.auto)
          Text("关闭").tag(InitiativeMode.off)
        }
        Stepper(value: budgetBinding, in: 0...200) {
          HStack {
            Text("每日预算")
            Spacer()
            Text("\(snapshot?.initiative.dailyHostLimit ?? 30) 次")
              .foregroundStyle(Theme.Palette.textSecondary)
          }
        }
        Text("今日已用 \(snapshot?.initiative.hostRequestsToday ?? 0) 次")
          .foregroundStyle(Theme.Palette.textSecondary)
      } header: {
        heading("主动与预算")
      }

      Section {
        Toggle("启用静默时段", isOn: quietEnabledBinding)
        if snapshot?.initiative.quietStartMinute != nil {
          Stepper(value: quietStartHourBinding, in: 0...23) {
            HStack {
              Text("开始")
              Spacer()
              Text(hourLabel(snapshot?.initiative.quietStartMinute))
                .foregroundStyle(Theme.Palette.textSecondary)
            }
          }
          Stepper(value: quietEndHourBinding, in: 0...23) {
            HStack {
              Text("结束")
              Spacer()
              Text(hourLabel(snapshot?.initiative.quietEndMinute))
                .foregroundStyle(Theme.Palette.textSecondary)
            }
          }
          Text(snapshot?.initiative.timeZoneIdentifier ?? "Asia/Shanghai")
            .foregroundStyle(Theme.Palette.textSecondary)
        }
      } header: {
        heading("静默时段")
      }

      Section {
        let items = snapshot?.subscriptions ?? []
        if items.isEmpty {
          Text("还没有订阅。用右上角添加本机 Git 或 GitHub 发布。")
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(items) { item in
          VStack(alignment: .leading, spacing: 6) {
            Text(sourceLabel(item.sourceKind)).font(.system(size: 15, weight: .semibold))
            Text(item.locator).foregroundStyle(Theme.Palette.textSecondary)
            Text(subscriptionMeta(item)).foregroundStyle(Theme.Palette.textSecondary)
            if item.enabled {
              PublicationControls(store: store, source: item.id, local: item.sourceKind == .localGit)
            }
            if let error = item.lastError {
              Text(error).foregroundStyle(Theme.Palette.textSecondary)
            }
            HStack(spacing: 12) {
              Button("取消本次") { cancelCheck(item.id) }
              if item.enabled {
                Button("停用") { disableSubscription(item.id) }
              }
              if item.authPaused {
                Button("授权后重试") { reauth(item.id) }
              }
            }
            .buttonStyle(.borderless)
          }
          .padding(.vertical, 4)
        }
      } header: {
        heading("已订阅来源")
      }

      Section {
        let notices = snapshot?.notices ?? []
        if notices.isEmpty {
          Text("没有待处理提醒。").foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(notices) { notice in
          VStack(alignment: .leading, spacing: 6) {
            Text(notice.body)
            Text(notice.status.rawValue).foregroundStyle(Theme.Palette.textSecondary)
            if !notice.read {
              Button("标为已读") { markRead(notice.dedupeKey) }.buttonStyle(.borderless)
            }
          }
        }
      } header: {
        heading("提醒")
      }

      if snapshot?.initiative.mode == .observe {
        Section {
          let candidates = snapshot?.observeCandidates ?? []
          if candidates.isEmpty {
            Text("观察模式只记录候选，不会自动建订阅。")
              .foregroundStyle(Theme.Palette.textSecondary)
          }
          ForEach(candidates) { candidate in
            VStack(alignment: .leading, spacing: 4) {
              Text(candidate.locator)
              Text(candidate.proposedAction).foregroundStyle(Theme.Palette.textSecondary)
              Text(candidate.evidence).foregroundStyle(Theme.Palette.textSecondary)
            }
          }
        } header: {
          heading("观察候选")
        }
      }
    }
  }

  @ViewBuilder private var memoryForm: some View {
    if snapshot?.initiative.knowledgeAvailable != true || snapshot?.initiative.wikiEnabled != true {
      Section {
        Text("个人 Wiki 当前不可用。").foregroundStyle(Theme.Palette.textSecondary)
      }
    } else {
      Section {
        TextField("搜索范围内的事实", text: $wikiQuery)
      } header: {
        heading("浏览")
      }
      Section {
        let facts = snapshot?.wikiFacts ?? []
        if facts.isEmpty {
          Text("这个范围还没有可显示的事实。")
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(facts) { fact in
          VStack(alignment: .leading, spacing: 6) {
            Text(fact.key).font(.system(size: 15, weight: .semibold))
            Text(fact.value)
            Text(wikiMeta(fact)).foregroundStyle(Theme.Palette.textSecondary)
            if correctingID == fact.id {
              TextField("纠正后的内容", text: $correction)
              Button("保存纠正") { saveCorrection(fact.id) }.buttonStyle(.borderless)
            }
            HStack(spacing: 12) {
              if fact.status != .confirmed {
                Button("确认") { confirmFact(fact.id) }
              }
              Button("纠正") {
                correctingID = fact.id
                correction = fact.value
              }
              Button("遗忘") { forgetFact(fact.id) }
            }
            .buttonStyle(.borderless)
          }
          .padding(.vertical, 4)
        }
      } header: {
        heading("范围内事实")
      }
    }
  }

  @ViewBuilder private var skillsForm: some View {
    if snapshot?.initiative.knowledgeAvailable != true || snapshot?.initiative.skillsEnabled != true {
      Section {
        Text("技能执行当前不可用。").foregroundStyle(Theme.Palette.textSecondary)
      }
    } else {
      Section {
        let skills = snapshot?.skills ?? []
        if skills.isEmpty {
          Text("还没有技能。用右上角添加候选步骤。")
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(skills) { skill in
          VStack(alignment: .leading, spacing: 8) {
            Text(skill.name).font(.system(size: 15, weight: .semibold))
            Text(skillMeta(skill)).foregroundStyle(Theme.Palette.textSecondary)
            ForEach(snapshot?.skillVersions[skill.id] ?? []) { version in
              VStack(alignment: .leading, spacing: 4) {
                Text("v\(version.version) · \(version.confirmed ? "已确认" : "未确认") · \(version.verified ? "已验证" : "未验证")")
                  .foregroundStyle(Theme.Palette.textSecondary)
                if let step = version.steps.first {
                  Text(step.instruction)
                }
                HStack(spacing: 12) {
                  if !version.confirmed {
                    Button("确认版本") { confirmSkillVersion(skill.id, version.version) }
                  }
                  if version.confirmed && !version.verified {
                    Button("记录验证") {
                      verifying = SkillVerifyTarget(skillID: skill.id, version: version.version)
                      verificationRunID = nil
                    }
                  }
                  if version.confirmed && version.verified {
                    Button("启用此版本") { enableSkillVersion(skill.id, version.version) }
                  }
                }
                .buttonStyle(.borderless)
              }
            }
            if let target = verifying, target.skillID == skill.id {
              let candidates = store.skillVerificationCandidates(skill.id, version: target.version)
              Picker("验证记录", selection: $verificationRunID) {
                Text(candidates.isEmpty ? "尚无匹配步骤的成功运行" : "选择成功运行").tag(UUID?.none)
                ForEach(candidates) { run in
                  Text(run.excerpt).lineLimit(1).tag(Optional(run.id))
                }
              }
              Button("提交验证") { submitVerification() }.buttonStyle(.borderless).disabled(verificationRunID == nil)
            }
            if versioningSkillID == skill.id {
              TextField("新版本步骤", text: $skillInstruction)
              TextField("验证方法", text: $skillMethod)
              Button("保存新版本") { saveSkillVersion(skill.id) }.buttonStyle(.borderless)
            }
            HStack(spacing: 12) {
              Button("新增版本") {
                versioningSkillID = skill.id
                skillInstruction = ""
                skillMethod = snapshot?.skillVersions[skill.id]?.last?.verificationMethod ?? ""
              }
              if skill.status != .disabled {
                Button("停用") { disableSkill(skill.id) }
              }
              Button("回滚") { rollbackSkill(skill.id) }
            }
            .buttonStyle(.borderless)
          }
          .padding(.vertical, 4)
        }
      } header: {
        heading("已验证版本")
      }
    }
  }

  @ViewBuilder private var addForm: some View {
    switch tab {
    case .subscriptions:
      Form {
        Picker("来源", selection: $addKind) {
          Text("本机 Git").tag(SubscriptionSourceKind.localGit)
          Text("GitHub 发布").tag(SubscriptionSourceKind.githubReleases)
        }
        TextField(addKind == .localGit ? "仓库绝对路径" : "owner/repo", text: $addLocator)
        TextField("影响判据（可选）", text: $addImpact)
        Button("创建订阅") { createSubscription() }
      }
      .formStyle(.grouped)
      .frame(maxHeight: 160)
    case .memory:
      Form {
        Picker("范围", selection: $wikiScope) {
          Text("此 Bot").tag(WikiScopeKind.bot)
          Text("当前项目").tag(WikiScopeKind.project)
          Text("用户").tag(WikiScopeKind.user)
        }
        TextField("键", text: $wikiKey)
        TextField("内容", text: $wikiValue)
        Button("写入事实") { createFact() }
      }
      .formStyle(.grouped)
      .frame(maxHeight: 160)
    case .skills:
      Form {
        TextField("技能名", text: $skillName)
        TextField("步骤", text: $skillInstruction)
        TextField("验证方法", text: $skillMethod)
        Button("提出候选") { createSkill() }
      }
      .formStyle(.grouped)
      .frame(maxHeight: 160)
    }
  }

  private func heading(_ title: String) -> some View {
    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.Palette.textPrimary)
  }

  private var modeBinding: Binding<InitiativeMode> {
    Binding(
      get: { snapshot?.initiative.mode ?? .off },
      set: { mode in
        _ = store.setPersonalAgentInitiativeMode(mode, agentID: agentID)
        reload()
      })
  }

  private var budgetBinding: Binding<Int> {
    Binding(
      get: { snapshot?.initiative.dailyHostLimit ?? 30 },
      set: { limit in
        _ = store.setPersonalAgentDailyHostLimit(limit, agentID: agentID)
        reload()
      })
  }

  private var quietEnabledBinding: Binding<Bool> {
    Binding(
      get: { snapshot?.initiative.quietStartMinute != nil && snapshot?.initiative.quietEndMinute != nil },
      set: { enabled in
        if enabled {
          _ = store.setPersonalAgentQuietHours(startMinute: 22 * 60, endMinute: 8 * 60, agentID: agentID)
        } else {
          _ = store.setPersonalAgentQuietHours(startMinute: nil, endMinute: nil, agentID: agentID)
        }
        reload()
      })
  }

  private var quietStartHourBinding: Binding<Int> {
    Binding(
      get: { (snapshot?.initiative.quietStartMinute ?? 22 * 60) / 60 },
      set: { hour in
        _ = store.setPersonalAgentQuietHours(
          startMinute: hour * 60, endMinute: snapshot?.initiative.quietEndMinute ?? 8 * 60,
          timeZone: snapshot?.initiative.timeZoneIdentifier ?? "Asia/Shanghai", agentID: agentID)
        reload()
      })
  }

  private var quietEndHourBinding: Binding<Int> {
    Binding(
      get: { (snapshot?.initiative.quietEndMinute ?? 8 * 60) / 60 },
      set: { hour in
        _ = store.setPersonalAgentQuietHours(
          startMinute: snapshot?.initiative.quietStartMinute ?? 22 * 60, endMinute: hour * 60,
          timeZone: snapshot?.initiative.timeZoneIdentifier ?? "Asia/Shanghai", agentID: agentID)
        reload()
      })
  }

  private func beginAdd() {
    adding = true
    statusMessage = nil
    if tab == .subscriptions, addLocator.isEmpty {
      addLocator = addKind == .localGit ? (snapshot?.workingDirectory ?? "") : ""
    }
  }

  private func reload() {
    snapshot = store.personalAgentSettings(agentID: agentID, threadID: threadID, wikiQuery: wikiQuery)
  }

  private func createSubscription() {
    let created = store.createPersonalAgentSubscription(
      agentID: agentID, threadID: threadID, sourceKind: addKind, locator: addLocator,
      impactCriteria: addImpact)
    statusMessage = created == nil ? "未能创建订阅。请检查路径或 owner/repo。" : nil
    if created != nil {
      adding = false
      addImpact = ""
    }
    reload()
  }

  private func cancelCheck(_ id: UUID) {
    statusMessage = store.cancelSubscriptionCheck(id) ? nil : "未能取消本次检查。"
    reload()
  }

  private func disableSubscription(_ id: UUID) {
    statusMessage = store.disableSubscription(id) ? nil : "未能停用订阅。"
    reload()
  }

  private func reauth(_ id: UUID) {
    statusMessage = store.resumeSourceAfterAuthorization(subscriptionID: id) ? nil : "未能恢复来源。"
    reload()
  }

  private func markRead(_ key: String) {
    statusMessage = store.markSubscriptionNoticeRead(key) ? nil : "未能标记已读。"
    reload()
  }

  private func createFact() {
    let created = store.rememberPersonalAgentWikiFact(
      agentID: agentID, threadID: threadID, key: wikiKey, value: wikiValue, scopeKind: wikiScope)
    statusMessage = created == nil ? (store.errorMessage ?? "未能写入事实。") : nil
    if created != nil {
      adding = false
      wikiKey = ""
      wikiValue = ""
    }
    reload()
  }

  private func confirmFact(_ id: UUID) {
    statusMessage = store.confirmWikiFact(id) == nil ? (store.errorMessage ?? "未能确认。") : nil
    reload()
  }

  private func saveCorrection(_ id: UUID) {
    let updated = store.correctWikiFact(id, value: correction)
    statusMessage = updated == nil ? (store.errorMessage ?? "未能纠正。") : nil
    if updated != nil { correctingID = nil }
    reload()
  }

  private func forgetFact(_ id: UUID) {
    statusMessage = store.forgetWikiFact(id) == nil ? (store.errorMessage ?? "未能遗忘。") : nil
    reload()
  }

  private func createSkill() {
    let created = store.proposePersonalAgentSkill(
      agentID: agentID, name: skillName, instruction: skillInstruction,
      verificationMethod: skillMethod)
    statusMessage = created == nil ? (store.errorMessage ?? "未能提出技能。") : nil
    if created != nil {
      adding = false
      skillName = ""
      skillInstruction = ""
      skillMethod = ""
    }
    reload()
  }

  private func saveSkillVersion(_ skillID: UUID) {
    let updated = store.addPersonalAgentSkillVersion(
      skillID: skillID, agentID: agentID, instruction: skillInstruction,
      verificationMethod: skillMethod)
    statusMessage = updated == nil ? (store.errorMessage ?? "未能新增版本。") : nil
    if updated != nil { versioningSkillID = nil }
    reload()
  }

  private func confirmSkillVersion(_ skillID: UUID, _ version: Int) {
    statusMessage = store.confirmSkill(skillID, version: version) == nil
      ? (store.errorMessage ?? "未能确认版本。") : nil
    reload()
  }

  private func submitVerification() {
    guard let target = verifying,
      let record = store.skillVerificationCandidates(target.skillID, version: target.version)
        .first(where: { $0.runID == verificationRunID }) else { return }
    let updated = store.verifySkill(
      target.skillID, version: target.version, runID: record.runID, evidence: record.evidence)
    statusMessage = updated == nil ? (store.errorMessage ?? "未能记录验证。") : nil
    if updated != nil { verifying = nil }
    reload()
  }

  private func enableSkillVersion(_ skillID: UUID, _ version: Int) {
    statusMessage = store.enableSkill(skillID, version: version) == nil
      ? (store.errorMessage ?? "未能启用。未验证版本会被拒绝。") : nil
    reload()
  }

  private func disableSkill(_ skillID: UUID) {
    statusMessage = store.disableSkill(skillID) == nil ? (store.errorMessage ?? "未能停用技能。") : nil
    reload()
  }

  private func rollbackSkill(_ skillID: UUID) {
    statusMessage = store.rollbackSkill(skillID) == nil ? (store.errorMessage ?? "未能回滚。") : nil
    reload()
  }

  private func sourceLabel(_ kind: SubscriptionSourceKind) -> String {
    switch kind {
    case .localGit: "本机 Git"
    case .githubReleases: "GitHub 发布"
    case .synthetic: "合成来源"
    }
  }

  private func subscriptionMeta(_ item: SubscriptionSnapshot) -> String {
    var parts = [
      item.origin == .explicit ? "明确委托" : "自动创建",
      item.enabled ? "启用中" : "已停用",
      item.baselineEstablished ? "已建基线" : "尚未建基线",
    ]
    if item.authPaused { parts.append("等待重新授权") }
    if let gap = item.coverageGap { parts.append(gap) }
    return parts.joined(separator: " · ")
  }

  private func wikiMeta(_ fact: WikiFactSnapshot) -> String {
    let scope: String
    switch fact.scope.kind {
    case .user: scope = "用户"
    case .project: scope = "项目"
    case .bot: scope = "Bot"
    case .visitor: scope = "访客"
    }
    return "\(scope) · \(fact.status.rawValue) · v\(fact.version) · \(fact.origin.rawValue)"
  }

  private func skillMeta(_ skill: SkillSnapshot) -> String {
    let verified = skill.lastVerifiedVersion.map { "已验证 v\($0)" } ?? "尚无已验证版本"
    return "\(skill.status.rawValue) · 当前 v\(skill.currentVersion) · \(verified)"
  }

  private func hourLabel(_ minute: Int?) -> String {
    guard let minute else { return "—" }
    return String(format: "%02d:00", minute / 60)
  }
}

private struct PublicationControls: View {
  let store: SessionStore
  let source: UUID
  let local: Bool
  @State private var changes: [PublicationChange] = []
  @State private var selected = ""
  @State private var repository = ""
  @State private var branch = ""
  @State private var baseline = ""
  @State private var paths = ""
  @State private var tests = ""
  @State private var analysis = ""
  @State private var due = Date.now.addingTimeInterval(3600)
  @State private var failure = ""
  @State private var preparing = false

  var body: some View {
    DisclosureGroup("按变更发布 PR") {
      VStack(alignment: .leading, spacing: 8) {
        Button("刷新变更") { reload() }
        Picker("来源变更", selection: $selected) {
          Text("选择待处理变更").tag("")
          ForEach(changes) { Text($0.title + " · " + $0.externalID).tag($0.id) }
        }
        if let item = changes.first(where: { $0.id == selected }) {
          if item.status == "new" {
            TextField("本地仓库绝对路径", text: $repository)
            TextField("目标分支", text: $branch)
            TextField("基线提交 SHA", text: $baseline)
            TextField("允许路径，以逗号分隔", text: $paths)
            TextField("可信测试命令，JSON 参数数组", text: $tests)
            Text("sourceID = " + source.uuidString).textSelection(.enabled)
              .font(.system(size: 11)).foregroundStyle(.secondary)
            if local {
              Button("从来源提交生成补丁") {
                preparing = true
                Task {
                  defer { preparing = false }
                  do {
                    let allowed = paths.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    let text = try await store.publicationAnalysis(subscriptionID: source,
                      changeID: item.externalID, repository: repository, baseline: baseline, allowedPaths: allowed)
                    guard selected == item.id else { return }
                    analysis = text
                    failure = ""
                  } catch { failure = String(describing: error) }
                }
              }.disabled(preparing)
            }
            TextField("结构化补丁 loki.managed-publication.diff.v1", text: $analysis, axis: .vertical)
              .lineLimit(2...5)
            DatePicker("计划发布时间", selection: $due)
            Button("仅生成草案并运行指定测试") {
              preparing = true
              Task { await prepare(item) }
            }.disabled(preparing)
          } else {
            Text([item.destination, item.due?.formatted(), item.prID, item.status, item.patchHash]
              .compactMap { $0 }.joined(separator: " · "))
              .font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
            if item.status == "draft", let hash = item.patchHash {
              Button("授权按时推送此补丁并创建 PR") {
                do {
                  try store.approvePublication(subscriptionID: source, changeID: item.externalID, patchHash: hash)
                  reload()
                } catch { failure = String(describing: error) }
              }
            }
            if ["draft", "scheduled", "publishing"].contains(item.status) {
              Button("撤销后续发布") {
                store.revokePublications(source, changes: [item.externalID])
                reload()
              }
            }
          }
        }
        if !failure.isEmpty { Text(failure).font(.system(size: 11)).foregroundStyle(.secondary) }
      }
      .font(.system(size: 13)).buttonStyle(.borderless)
    }
    .onAppear { reload() }
  }

  private func reload() {
    failure = ""
    changes = store.publicationChanges(subscriptionID: source)
  }

  private func prepare(_ item: PublicationChange) async {
    defer { preparing = false }
    do {
      let args = try JSONDecoder().decode([String].self, from: Data(tests.utf8))
      let allowed = paths.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      let auth = ManagedPublicationAuthorization(repository: repository, targetBranch: branch,
        baselineCommit: baseline, allowedPathPrefixes: allowed, allowedActions: [],
        authorizationVersion: 1, instructionVersion: 1, changeID: item.externalID, trustedTestCommand: args)
      _ = try await store.preparePublication(subscriptionID: source, authorization: auth,
        analysis: analysis, publishAt: due)
      reload()
    } catch { failure = String(describing: error) }
  }
}
