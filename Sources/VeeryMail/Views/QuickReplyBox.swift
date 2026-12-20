import SwiftUI
import VeeryMailCore

/// Reply without leaving the conversation: a field at the bottom of the reader. It sends through
/// the outbox like any message (Undo Send applies), adds the usual signature and quote, and can
/// move into a full compose window for formatting, attachments or more recipients.
struct QuickReplyBox: View {
    @Environment(MailStore.self) private var store
    /// The newest message in the conversation.
    let email: EmailDetail
    let palette: ReaderPalette

    @State private var expanded = false
    @State private var sending = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var reply: Binding<QuickReply> {
        Binding(
            get: {
                // Keep what's been typed, even if a newer message arrived; otherwise reply to the newest.
                if let saved = store.quickReplies[email.threadId], !saved.isEmpty || saved.email.id == email.id { return saved }
                return QuickReply(email: email)
            },
            set: { store.quickReplies[email.threadId] = $0 })
    }

    private var isOpen: Bool { expanded || !reply.wrappedValue.isEmpty }

    private var recipients: [EmailAddress] {
        let r = reply.wrappedValue
        guard let draft = store.replyDraft(all: r.replyAll, to: r.email) else { return [] }
        return EmailAddress.parseList(draft.to) + EmailAddress.parseList(draft.cc)
    }

    private var firstName: String {
        guard let first = recipients.first else { return "sender" }
        let name = first.cleaned.name
        return name.split(separator: " ").first.map(String.init) ?? name
    }

    private var fieldBackground: Color { palette.isDark ? Color.white.opacity(0.045) : Color.white.opacity(0.6) }

    var body: some View {
        Group {
            if isOpen { editor } else { prompt }
        }
        .padding(.top, Theme.Space.xl)
        .animation(.easeOut(duration: 0.15), value: isOpen)
        .onChange(of: email.threadId) { _, _ in expanded = false; problem = nil }
        .onAppear {
            // UI tests (demo mode only): start with text in the box.
            if store.isDemo, store.quickReplies[email.threadId] == nil,
               let text = UserDefaults.standard.string(forKey: "uitest.quickReply"), !text.isEmpty {
                reply.wrappedValue.text = text
            }
        }
    }

    /// The closed state: one quiet line that invites a reply.
    private var prompt: some View {
        Button {
            expanded = true
            focusSoon()
        } label: {
            HStack(spacing: Theme.Space.s + 2) {
                Image(systemName: "arrowshape.turn.up.left")
                    .foregroundStyle(palette.accent)
                Text("Reply to \(firstName)…")
                    .foregroundStyle(palette.secondary)
                Spacer()
            }
            .font(Theme.Typeface.body)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(fieldBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.rule))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reply to \(firstName)")
        .accessibilityHint("Opens a reply box under the conversation")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s + 2) {
            HStack(spacing: Theme.Space.s) {
                Text("To " + recipients.map { $0.cleaned.name }.joined(separator: ", "))
                    .font(Theme.Typeface.meta)
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if store.replyAllAddsPeople(reply.wrappedValue.email) {
                    Toggle("Reply All", isOn: reply.replyAll)
                        .toggleStyle(.checkbox)
                        .font(Theme.Typeface.meta)
                        .foregroundStyle(palette.secondary)
                }
            }
            TextEditor(text: reply.text)
                .font(Theme.Typeface.body)
                .foregroundStyle(palette.text)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 96, maxHeight: 280)
                .focused($focused)
                .accessibilityLabel("Reply")
            // The hint drops out first when the reader is narrow, so the buttons keep their labels.
            ViewThatFits(in: .horizontal) {
                footer(hint: true)
                footer(hint: false)
            }
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(fieldBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(focused ? palette.accent.opacity(0.7) : palette.rule, lineWidth: focused ? 1.5 : 1))
        .onExitCommand {
            // Esc closes an empty box; typed text stays until it's sent or discarded.
            if reply.wrappedValue.isEmpty { expanded = false; focused = false }
        }
    }

    private func footer(hint: Bool) -> some View {
        HStack(spacing: Theme.Space.s + 2) {
            Button(sending ? "Sending…" : "Send") { send() }
                .primaryButton()
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(reply.wrappedValue.isEmpty || sending)
                .help("Send (⌘↩). Undo Send applies as usual.")
            Button("Open in Window") {
                store.openQuickReplyInWindow(reply.wrappedValue)
                expanded = false
            }
            .fixedSize()
            .help("Continue in a compose window, for formatting, attachments and more recipients")
            Spacer(minLength: Theme.Space.s)
            if hint {
                Text("⌘↩ to send")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .fixedSize()
            }
            Button("Discard") {
                store.quickReplies[email.threadId] = nil
                expanded = false
                problem = nil
            }
            .buttonStyle(.plain)
            .font(Theme.Typeface.meta)
            .foregroundStyle(palette.secondary)
            .fixedSize()
        }
    }

    private func focusSoon() {
        DispatchQueue.main.async { focused = true }
    }

    private func send() {
        guard !sending else { return }
        sending = true
        problem = nil
        let current = reply.wrappedValue
        Task {
            problem = await store.sendQuickReply(current)
            sending = false
            if problem == nil { expanded = false; focused = false }
        }
    }
}
