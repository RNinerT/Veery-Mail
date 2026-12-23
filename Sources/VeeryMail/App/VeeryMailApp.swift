import AppKit
import VeeryMailCore
import SwiftUI
import UserNotifications

@main
struct VeeryMailApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = MailStore()
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        WindowGroup("Veery Mail", id: "main") {
            RootView()
                .environment(store)
                .background(WindowAccessor { KeyWindowTracker.shared.register($0) })
                .frame(minWidth: 900, minHeight: 560)
                .onOpenURL { store.composeMailto($0) }
                .veeryTheme(appearance)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { MailCommands(store: store) }

        // Each message being written gets its own movable window.
        WindowGroup("New Message", id: "compose", for: UUID.self) { $id in
            if let id {
                ComposeWindow(id: id)
                    .environment(store)
                    .veeryTheme(appearance)
            }
        }
        .defaultSize(width: 720, height: 640)
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(store)
                .veeryTheme(appearance)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // When launched via `swift run` there is no bundle; make it a regular foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        _ = UpdateManager.shared   // starts the scheduled update checks in signed releases
        // Notifications need an app bundle (not available under `swift run`).
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    /// A click on a new-mail notification, or one of its buttons.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let emailId = response.notification.request.identifier
        let threadId = response.notification.request.content.userInfo[MailNotification.threadKey] as? String
        let action = response.actionIdentifier
        await MainActor.run {
            MailStore.current?.handleNotification(emailId: emailId, threadId: threadId, action: action)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting never loses mail:
    /// - messages still in their Undo window are sent now or kept for the next launch (the user chooses);
    /// - open compose windows with unsaved edits are saved to Drafts first, and a failed save cancels the quit
    ///   unless the user chooses to quit anyway;
    /// - a send already in progress gets a moment to finish; if it can't, it is checked on next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store = MailStore.current else { return .terminateNow }
        let queued = store.outbox.items.filter { if case .queued = $0.state { return true } else { return false } }
        let openDirty = store.composeDrafts.keys.filter { id in
            guard let d = store.composeDrafts[id] else { return false }
            return !d.isEmpty && store.isDirty(id)
        }
        let typedReplies = store.quickReplies.values.contains { !$0.isEmpty }
        if queued.isEmpty && openDirty.isEmpty && !typedReplies && store.outbox.submittingCount == 0 { return .terminateNow }

        var sendQueued = false
        if !queued.isEmpty {
            let alert = NSAlert()
            alert.messageText = queued.count == 1 ? "A message is waiting to send." : "\(queued.count) messages are waiting to send."
            alert.informativeText = "Send now, or keep them in Veery Mail’s outbox and decide the next time you open it."
            alert.addButton(withTitle: "Send Now and Quit")
            alert.addButton(withTitle: "Keep for Later and Quit")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: sendQueued = true
            case .alertSecondButtonReturn: sendQueued = false
            default: return .terminateCancel
            }
        }

        // Text typed in the reader's reply box is saved to Drafts like an open compose window.
        let dirty = openDirty + store.stageQuickRepliesAsDrafts()
        Task { @MainActor in
            NSApp.reply(toApplicationShouldTerminate: await Self.prepareToQuit(store, sendQueued: sendQueued, queued: queued, dirty: dirty))
        }
        return .terminateLater
    }

    private static func prepareToQuit(_ store: MailStore, sendQueued: Bool, queued: [OutboxItem], dirty: [UUID]) async -> Bool {
        if sendQueued {
            for item in queued { store.outbox.sendNow(item.id) }
        } else {
            store.outbox.suspendForQuit()
        }
        var failedSaves = 0
        for id in dirty {
            if !(await store.saveDraft(id)) { failedSaves += 1 }
        }
        if failedSaves > 0 {
            let alert = NSAlert()
            alert.messageText = failedSaves == 1 ? "A draft couldn’t be saved." : "\(failedSaves) drafts couldn’t be saved."
            alert.informativeText = "Quitting now will lose the unsaved changes in \(failedSaves == 1 ? "that window" : "those windows")."
            alert.addButton(withTitle: "Keep Open")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn { return false }
        }
        if !(await store.outbox.waitForInFlight(timeout: 20)) {
            // Left as "submitting" on disk; the next launch asks Fastmail whether it went out.
            store.outbox.suspendForQuit()
        }
        return true
    }
}

struct MailCommands: Commands {
    let store: MailStore
    @MainActor private var windows: KeyWindowTracker { .shared }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if UpdateManager.shared.isAvailable {
                Button("Check for Updates…") { UpdateManager.shared.checkForUpdates() }
                    .disabled(!UpdateManager.shared.canCheck)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Message") { store.compose() }
                .keyboardShortcut("n")
        }
        CommandMenu("Message") {
            // Message commands act on the main window's selection, so they're off while a compose
            // window, Settings or a sheet is in front.
            let off = !windows.mailWindowIsKey
            Button("Reply") { MessageCommand.run { store.reply(all: false) } }
                .keyboardShortcut("r")
                .disabled(off || store.thread.isEmpty)
            Button("Reply All") { MessageCommand.run { store.reply(all: true) } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(off || store.thread.isEmpty)
            Button("Forward") { MessageCommand.run { store.forward() } }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(off || store.thread.isEmpty)
            Divider()
            Button("Archive") {
                MessageCommand.run(whileTyping: .useSelectionForFind) { store.archive() }
            }
            .keyboardShortcut("e", modifiers: [.command])
            .disabled(off || store.selection.isEmpty)
            Button("Move to Trash") {
                // While typing (for example in the search field), ⌘⌫ deletes to the start of the line.
                MessageCommand.run(whileTyping: .text(#selector(NSTextView.deleteToBeginningOfLine(_:)))) { store.trash() }
            }
            .keyboardShortcut(.delete, modifiers: [.command])
            .disabled(off || store.selection.isEmpty)
            Button("Delete Permanently…") {
                MessageCommand.run(whileTyping: .ignore) { store.requestPermanentDelete() }
            }
            .keyboardShortcut(.delete, modifiers: [.command, .option])
            .disabled(off || store.selection.isEmpty)
            Button("Mark as Spam") { MessageCommand.run(whileTyping: .ignore) { store.markSpam() } }
                .keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(off || store.selection.isEmpty)
            Divider()
            Button("Toggle Read") { MessageCommand.run { store.toggleRead() } }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(off || store.selection.isEmpty)
            let flagged = !store.selectedRows.isEmpty && store.selectedRows.allSatisfy { store.isFlagged($0) }
            Button(flagged ? "Unflag" : "Flag") { MessageCommand.run { store.toggleFlag() } }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(off || store.selection.isEmpty)
            Divider()
            Button("Add to Calendar…") { MessageCommand.run { store.addOpenMessageToCalendar() } }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(off || store.thread.isEmpty)
            Button("Summarize with AI") { MessageCommand.run { store.ai.summarize(store.thread) } }
                .keyboardShortcut("y", modifiers: [.command, .option])
                .disabled(off || store.thread.isEmpty || !(store.ai.isEnabled || store.isDemo))
        }
        CommandGroup(after: .toolbar) {
            Button("Bigger List Text") { ListFormat.adjustFontSize(by: 1) }
                .keyboardShortcut("=")
            Button("Smaller List Text") { ListFormat.adjustFontSize(by: -1) }
                .keyboardShortcut("-")
            Button("Default List Text Size") {
                ListFormat.resetFontSizes()
            }
            .keyboardShortcut("0")
            Divider()
        }
        // ⌘F goes to the mail search field; in a compose window it finds text in the message.
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Search Mail") { SearchFocus.begin(store) }
                .keyboardShortcut("f")
        }
        CommandGroup(after: .sidebar) {
            Button("Command Palette…") { store.showCommandPalette = true }
                .keyboardShortcut("k")
                .disabled(!windows.mailWindowIsKey)
            Button("Refresh") { Task { await store.syncNow() } }
                .keyboardShortcut("r", modifiers: [.command, .option])
            if store.supportsMaskedEmail || store.isDemo {
                Button("Masked Email…") { store.showMaskedEmail = true }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
    }
}
