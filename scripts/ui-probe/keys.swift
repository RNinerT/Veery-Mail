// Types text or presses a shortcut for UI probing in CI.
// Usage: keys type "some text" | keys cmd-f | keys return | keys escape | keys down
import CoreGraphics
import Foundation

func post(_ key: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        e?.flags = flags
        if let text { var chars = Array(text.utf16); e?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars) }
        e?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
}
let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "type": for ch in args.dropFirst().joined(separator: " ") { post(0, text: String(ch)); usleep(40_000) }
case "cmd-f": post(3, flags: .maskCommand)
case "return": post(36)
case "escape": post(53)
case "down": post(125)
case "cmd-comma": post(43, flags: .maskCommand)
case "cmd-n": post(45, flags: .maskCommand)
case "cmd-v": post(9, flags: .maskCommand)
case "cmd-delete": post(51, flags: .maskCommand)
case "cmd-return": post(36, flags: .maskCommand)
case "opt-cmd-a": post(0, flags: [.maskCommand, .maskAlternate])
case "s": post(1, text: "s")
case "cmd-w": post(13, flags: .maskCommand)
default: break
}
