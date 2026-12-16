// Scrolls at a point for UI probing in CI. Usage: scroll x y lines (negative = down)
import CoreGraphics
import Foundation

let a = CommandLine.arguments.dropFirst().compactMap(Double.init)
CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: a[0], y: a[1]), mouseButton: .left)?
    .post(tap: .cghidEventTap)
usleep(100_000)
for _ in 0..<abs(Int(a[2])) {
    CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: a[2] < 0 ? -3 : 3, wheel2: 0, wheel3: 0)?
        .post(tap: .cghidEventTap)
    usleep(30_000)
}
