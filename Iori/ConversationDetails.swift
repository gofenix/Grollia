import AppKit
import IoriCore
import SwiftUI

struct ConversationDetails: View {
  let thread: ChatThread
  let store: SessionStore
  let jumpTo: (UUID) -> Void
  let teach: () -> Void
  let settings: () -> Void
  let openArtifact: (ConversationArtifact) -> Void
  @State private var tab = Tab.activity

  private enum Tab: String, CaseIterable {
    case activity = "Activity"
    case library = "Library"

    var symbol: String { self == .activity ? "bolt" : "tray.full" }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 9) {
        if thread.kind == .direct, let agent = thread.agent {
          AvatarView(style: agent.avatarStyle, size: 32)
        } else {
          RoomMark(members: thread.members, size: 32)
        }
        Text(thread.title).font(Theme.Typography.h2).lineLimit(1)
        Spacer()
        Button(action: settings) { Image(systemName: "gearshape") }
          .buttonStyle(.borderless).help("Conversation settings")
          .accessibilityLabel("Conversation settings")
      }
      Picker("Details", selection: $tab) {
        ForEach(Tab.allCases, id: \.self) { tab in
          Label(tab.rawValue, systemImage: tab.symbol).labelStyle(.titleAndIcon).tag(tab)
        }
      }
      .pickerStyle(.segmented).labelsHidden()
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          switch tab {
          case .activity: activity
          case .library: library
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(height: 280)
    }
    .padding(16).frame(width: 340)
  }

  private var activity: some View {
    let workers = store.activeWorkers(in: thread)
    let tasks = thread.savedTasks
    let working = store.isBusy(thread) || !workers.isEmpty
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        FeatureGlyph(symbol: working ? "bolt.fill" : "desktopcomputer")
        Text(working ? "Working on this Mac" : "Mac ready")
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
      }
      ForEach(workers, id: \.id) { worker in
        VStack(alignment: .leading, spacing: 4) {
          Text(store.originPrompt(for: worker, in: thread)).lineLimit(2)
          HStack {
            Text(worker.run == nil ? "Queued" : "In progress").foregroundStyle(.secondary)
            Spacer()
            if store.canStopWorker(worker) {
              Button("Stop") { store.stopWorker(worker) }.buttonStyle(.borderless)
            }
          }
          .font(Theme.Typography.meta)
        }
      }
      if thread.kind == .direct {
        Divider()
        HStack {
          Label("Saved tasks", systemImage: "calendar")
            .font(Theme.Typography.h3)
          Spacer()
          Button("Teach a task", systemImage: "plus", action: teach).disabled(thread.archived)
            .buttonStyle(.borderless)
        }
        if tasks.isEmpty {
          Text("Save something you want this bot to do again.")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
        ForEach(tasks) { task in
          HStack(alignment: .top, spacing: 10) {
            FeatureGlyph(symbol: task.dailyMinute == nil ? "bolt.fill" : "calendar",
              color: .violet)
            VStack(alignment: .leading, spacing: 4) {
              Text(task.name).lineLimit(2)
              if workers.contains(where: { $0.savedTaskID == task.id }) {
                Text("In progress").font(Theme.Typography.meta).foregroundStyle(.secondary)
              }
              if let next = task.nextRun {
                Text("Next · \(next.formatted(date: .abbreviated, time: .shortened))")
                  .font(Theme.Typography.meta).foregroundStyle(.secondary)
              } else {
                Text(task.dailyMinute == nil ? "On demand" : "Paused")
                  .font(Theme.Typography.meta).foregroundStyle(.secondary)
              }
            }
            Spacer(minLength: 0)
            Menu {
              Button("Run now", systemImage: "play.fill") { store.runTask(task.id, in: thread) }
                .disabled(thread.archived || workers.contains { $0.savedTaskID == task.id })
              if task.dailyMinute != nil {
                Button(task.nextRun == nil ? "Resume daily run" : "Pause daily run",
                  systemImage: task.nextRun == nil ? "play.circle" : "pause.circle") {
                  store.pauseTask(task.id, paused: task.nextRun != nil, in: thread)
                }
              }
              Divider()
              Button("Remove task", systemImage: "trash", role: .destructive) {
                store.removeTask(task.id, in: thread)
              }
            } label: { Image(systemName: "ellipsis.circle") }
              .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
              .accessibilityLabel("Actions for \(task.name)")
          }
        }
      }
    }
  }

  private var library: some View {
    let visible = thread.orderedMessages.filter { !$0.hidden && !$0.isInFlightWorker }
    let delivered = Set(visible.filter { $0.kind == .workerResult }.compactMap {
      $0.workerTaskID ?? $0.replyToID
    })
    let results = visible.reversed().filter {
      $0.kind == .workerResult
        || ($0.isWorkerTask && $0.run?.status == .completed && !delivered.contains($0.id))
    }
    let files = visible.reversed().flatMap { message in
      message.orderedAttachments.map { (message.id, $0) }
    }
    let artifacts = visible.reversed().flatMap { message in
      message.artifacts.map { (message.id, $0) }
    }
    return VStack(alignment: .leading, spacing: 10) {
      if artifacts.isEmpty && results.isEmpty && files.isEmpty {
        VStack(spacing: 10) {
          FeatureGlyph(symbol: "tray.full.fill", color: .violet, size: 48)
          Text("Pages, apps, task results and conversation files will appear here.")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 26)
      }
      ForEach(ConversationArtifact.Kind.allCases, id: \.self) { kind in
        let section = artifacts.filter { $0.1.kind == kind }
        if !section.isEmpty {
          Text(kind.rawValue).font(Theme.Typography.h3)
          ForEach(section, id: \.1.id) { messageID, artifact in
            HStack {
              Button { openArtifact(artifact) } label: {
                HStack(spacing: 8) {
                  FeatureGlyph(symbol: kind.symbol, color: kind.iconColor)
                  Text(artifact.title).lineLimit(1)
                }
              }
              .buttonStyle(.borderless)
              Spacer()
              Button { jumpTo(messageID) } label: { Image(systemName: "arrow.up.right") }
                .buttonStyle(.borderless).help("Jump to task result")
                .accessibilityLabel("Jump to task that produced \(artifact.title)")
            }
          }
        }
      }
      if !results.isEmpty {
        Text("Task results").font(Theme.Typography.h3)
        ForEach(results, id: \.id) { result in
          Button { jumpTo(result.id) } label: {
            HStack(spacing: 8) {
              FeatureGlyph(symbol: "checkmark.seal.fill", color: .moss)
              Text(result.workerTask?.dispatchedTask ?? ReplyMarkdown.preview(result.displayReplyText))
                .lineLimit(2).multilineTextAlignment(.leading)
            }
          }
          .buttonStyle(.borderless)
        }
      }
      if !files.isEmpty {
        Text("Files").font(Theme.Typography.h3)
        ForEach(files, id: \.1.id) { messageID, file in
          HStack {
            Button { NSWorkspace.shared.open(file.url) } label: {
              HStack(spacing: 8) {
                file.fileGlyph()
                Text(file.filename).lineLimit(1)
              }
            }
            .buttonStyle(.borderless)
            Spacer()
            Button { jumpTo(messageID) } label: { Image(systemName: "arrow.up.right") }
              .buttonStyle(.borderless).help("Jump to message")
              .accessibilityLabel("Jump to message with \(file.filename)")
          }
        }
      }
    }
  }
}

struct TeachTaskSheet: View {
  let thread: ChatThread
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var prompt = ""
  @State private var daily = false
  @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now) ?? .now

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 9) {
        FeatureGlyph(symbol: "calendar.badge.plus", color: .violet, size: 34)
        Text("Teach a task").font(Theme.Typography.h2)
      }
      TextField("Task name", text: $name)
      TextField("What should \(thread.title) do?", text: $prompt, axis: .vertical)
        .lineLimit(4...10)
      Toggle("Run every day", isOn: $daily)
      if daily {
        DatePicker("Run at", selection: $time, displayedComponents: .hourAndMinute)
        Text("Runs while Iori is running on this Mac, even with its window closed.")
          .font(Theme.Typography.meta).foregroundStyle(.secondary)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save task") {
          let components = Calendar.current.dateComponents([.hour, .minute], from: time)
          let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
          if store.teachTask(name: name, prompt: prompt, dailyMinute: daily ? minute : nil, in: thread) {
            dismiss()
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(22).frame(width: 380)
  }
}
