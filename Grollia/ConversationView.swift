import SwiftUI
import GrolliaCore

struct ConversationView: View {
    @Bindable var thread: ChatThread
    let store: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "text.alignleft").foregroundStyle(Color.grolliaGreen)
                VStack(alignment: .leading, spacing: 3) {
                    Text(thread.title).font(.headline).lineLimit(1)
                    Text("\(thread.agent?.name ?? "Assistant") · 1:1 conversation")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Runtime not connected").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28).padding(.vertical, 18)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        if thread.messages.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("A fresh conversation").font(.title2.weight(.semibold))
                                Text("Write a message to \(thread.agent?.name ?? "your assistant"). This preview saves it locally; runtime connections come later.")
                                    .foregroundStyle(.secondary)
                            }.padding(.vertical, 50)
                        }
                        ForEach(thread.orderedMessages) { message in
                            MessageView(message: message, agentName: thread.agent?.name ?? "Assistant") { prompt in
                                store.send(prompt, in: thread)
                            }
                            .id(message.id)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 32).padding(.vertical, 30)
                }
                .defaultScrollAnchor(.top)
                .onChange(of: thread.messages.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
            ComposerView(thread: thread, store: store)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct ComposerView: View {
    @Bindable var thread: ChatThread
    let store: SessionStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 8) {
                TextField("Message \(thread.agent?.name ?? "assistant")…", text: $thread.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(2...6)
                    .font(.system(size: 14)).padding(.top, 3)
                    .accessibilityLabel("Message")
                HStack {
                    Text("Preview · Messages stay on this Mac").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { store.send(thread.draft, in: thread) } label: {
                        Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold))
                            .frame(width: 32, height: 28)
                    }
                    .buttonStyle(.borderedProminent).tint(.grolliaGreen)
                    .disabled(thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send message")
                    .help("Send message (⌘Return)")
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.14), lineWidth: 1))
            Text("No CLI processes run in this preview.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 18)
        .onChange(of: thread.draft) { _, _ in store.save() }
    }
}

private struct MessageView: View {
    let message: Message
    let agentName: String
    let send: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: message.role == .user ? "person.crop.circle" : "asterisk.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(message.role == .user ? Color.secondary : .grolliaGreen)
                Text(message.role == .user ? "You" : agentName).font(.system(size: 13, weight: .semibold))
                if message.run?.isDemo == true { Text("STATIC SAMPLE").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary) }
                Spacer()
                Text(message.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
            }
            if message.role == .assistant {
                MarkdownView(source: message.text)
            } else {
                Text(message.text).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
            }
            if let run = message.run, !run.steps.isEmpty { ToolTraceView(run: run) }
            if !message.followUps.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { chips }
                    VStack(alignment: .leading, spacing: 8) { chips }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var chips: some View {
        ForEach(Array(message.followUps.enumerated()), id: \.offset) { _, followUp in
            Button { send(followUp.prompt) } label: {
                HStack(spacing: 8) { Text(followUp.label); Image(systemName: "arrow.up.left").font(.caption) }
                    .padding(.vertical, 5)
            }
            .buttonStyle(.bordered).controlSize(.regular)
            .help(followUp.prompt)
        }
    }
}

private struct ToolTraceView: View {
    let run: Run
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(run.orderedSteps) { step in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Label(step.name, systemImage: "checkmark.circle").font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Text("\(step.duration, specifier: "%.1f")s").monospacedDigit()
                        }
                        Text(step.summary)
                        if let result = step.result { Text(result).foregroundStyle(.secondary) }
                        Text("call_id: \(step.callID)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption).padding(.top, 12).padding(.leading, 4)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                Text("\(run.steps.count) steps")
                Text("·")
                Text("\(run.duration, specifier: "%.1f")s").monospacedDigit()
                Text("· Sample activity").foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}
