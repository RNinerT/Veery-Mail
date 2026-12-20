import AppKit
import Observation

/// Knows whether the main mail window is the one in front, so message commands (⌘⌫ Move to
/// Trash, ⌘E Archive, ⌘R Reply…) never act on the inbox selection while you type in a compose
/// window, Settings or a sheet.
@MainActor
@Observable
final class KeyWindowTracker {
    static let shared = KeyWindowTracker()

    /// True while a main mail window is the key window.
    private(set) var mailWindowIsKey = true
    private let mailWindows = NSHashTable<NSWindow>.weakObjects()

    private init() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { KeyWindowTracker.shared.update() }
            }
        }
    }

    /// Called by the main window's content when it is placed in a window.
    func register(_ window: NSWindow) {
        mailWindows.add(window)
        update()
    }

    private func update() {
        let isKey = NSApp.keyWindow.map { mailWindows.contains($0) } ?? false
        if isKey != mailWindowIsKey { mailWindowIsKey = isKey }
    }

    /// True while text is being edited in the key window (a text field, the search field or a
    /// message body). Shortcuts that also mean something while typing give way to the text.
    static var isEditingText: Bool {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return textView.isEditable
    }
}

/// Runs a message command chosen from the menu or its shortcut, only for the main window.
/// While the user is typing there (the search field, the reply box), a shortcut that also means
/// something in text does that instead, and destructive ones do nothing.
@MainActor
enum MessageCommand {
    enum WhileTyping {
        /// Run the command anyway (Reply, Forward, Toggle Read…).
        case run
        /// Do nothing (destructive commands such as Mark as Spam).
        case ignore
        /// Send this text command instead (⌘⌫ deletes to the start of the line).
        case text(Selector)
        /// ⌘E: put the selected text in the Find field, as in any Mac text view.
        case useSelectionForFind
    }

    static func run(whileTyping: WhileTyping = .run, _ action: () -> Void) {
        // Text first, in any window: if the menu item still caught the key (for example in a
        // compose window), the text keeps its usual meaning.
        if KeyWindowTracker.isEditingText {
            switch whileTyping {
            case .run: break
            case .ignore: return
            case .text(let selector):
                _ = NSApp.sendAction(selector, to: nil, from: nil)
                return
            case .useSelectionForFind:
                let item = NSMenuItem()
                item.tag = NSTextFinder.Action.setSearchString.rawValue
                _ = NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: item)
                return
            }
        }
        guard KeyWindowTracker.shared.mailWindowIsKey else { return }
        action()
    }
}
