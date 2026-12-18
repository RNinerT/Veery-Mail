// Puts sample formatted text (black ink, Times, a list, a red word, a link) on the clipboard,
// the way copying from a web page does. Used by the UI probe to test pasting into compose.
import AppKit

let html = """
<html><body style="font-family:Times;color:#000000;background:#ffffff">
<p><b>Before you start</b></p>
<ul><li>Your Mac needs macOS 14 or later.</li><li>You need a Fastmail account.</li></ul>
<p><b>Install</b></p>
<ol><li>Go to <a href="https://example.com/releases">the releases page</a>.</li><li>Open the <span style="color:#d00000">downloaded</span> file.</li></ol>
<p>Thanks, <i>Chris</i></p>
</body></html>
"""
let pb = NSPasteboard.general
pb.clearContents()
pb.setString(html, forType: .html)
pb.setString("Before you start\nYour Mac needs macOS 14 or later.", forType: .string)
print("clipboard types:", pb.types?.map(\.rawValue) ?? [])
