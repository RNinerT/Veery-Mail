import AppKit
import Foundation
import UserNotifications
import VeeryMailCore

/// New-mail notifications: clicking one opens that conversation; its buttons archive it,
/// mark it read or start a reply without hunting for it in the list.
enum MailNotification {
    static let categoryId = "veery.newMail"
    static let threadKey = "threadId"
    static let archive = "veery.archive"
    static let markRead = "veery.markRead"
    static let reply = "veery.reply"

    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryId,
            actions: [
                UNNotificationAction(identifier: archive, title: "Archive", options: []),
                UNNotificationAction(identifier: markRead, title: "Mark as Read", options: []),
                UNNotificationAction(identifier: reply, title: "Reply", options: [.foreground]),
            ],
            intentIdentifiers: [],
            options: [])
    }
}

extension MailStore {
    /// Handles a click on a notification (`action` is the default action) or one of its buttons.
    /// The notification's identifier is the email's id.
    func handleNotification(emailId: String, threadId: String?, action: String) {
        guard phase == .ready, !isDemo else { return }
        switch action {
        case MailNotification.archive:
            Task { if let row = await summary(forEmail: emailId) { archive([row]) } }
        case MailNotification.markRead:
            Task { if let row = await summary(forEmail: emailId) { setRead(true, rows: [row]) } }
        case MailNotification.reply:
            openFromNotification(emailId: emailId, threadId: threadId, thenReply: true)
        default:
            openFromNotification(emailId: emailId, threadId: threadId, thenReply: false)
        }
    }

    /// Shows the message in the Inbox (or on its own when it isn't in the list yet) and opens it.
    private func openFromNotification(emailId: String, threadId: String?, thenReply: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain && $0.isVisible && !($0.identifier?.rawValue.contains("compose") ?? false) }?
            .makeKeyAndOrderFront(nil)
        workspace = .mail
        if let inbox = mailbox(role: "inbox"), source != .mailbox(inbox.id) { source = .mailbox(inbox.id) }
        // The list shows one row per conversation, so match the conversation too.
        if let row = messages.first(where: { $0.id == emailId }) ?? messages.first(where: { $0.threadId == threadId }) {
            selection = [row.id]
            listCursorId = row.id
            selectionChanged()
        } else {
            showLinkedMessage(emailId)
        }
        guard thenReply else { return }
        let gen = generation
        Task {
            // Reply once the conversation has loaded (it's usually cached or prefetched).
            for _ in 0..<40 {
                guard isLive(gen) else { return }
                if let last = thread.last, last.threadId == (threadId ?? last.threadId) {
                    reply(all: false, to: last)
                    return
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    /// The list row for an email, fetching its headers when it isn't loaded.
    private func summary(forEmail emailId: String) async -> EmailSummary? {
        if let row = messages.first(where: { $0.id == emailId }) ?? inboxRecent.first(where: { $0.id == emailId }) {
            return row
        }
        guard let client else { return nil }
        let gen = generation
        guard let row = try? await client.summaries(ids: [emailId]).first, isLive(gen) else { return nil }
        return row
    }
}
