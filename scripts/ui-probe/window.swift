// Clicks inside a window found by title, at a fraction of its size. Usage: window "New Message" 0.5 0.6
import CoreGraphics
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
let title = args[0]
let fx = Double(args[1]) ?? 0.5, fy = Double(args[2]) ?? 0.5
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
guard let win = list.first(where: { ($0[kCGWindowName as String] as? String) == title }),
      let b = win[kCGWindowBounds as String] as? [String: Double] else {
    print("no window titled \(title); windows:", list.compactMap { $0[kCGWindowName as String] as? String })
    exit(1)
}
let p = CGPoint(x: b["X"]! + b["Width"]! * fx, y: b["Y"]! + b["Height"]! * fy)
print("clicking \(title) at \(p)")
for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
}
