import AppKit
import SwiftUI
import VeeryMailCore

/// Drives one compose window's text view: formatting commands, selection access for AI
/// rewrites, and export to plain text, RTF and email-safe HTML.
@MainActor
final class RichTextController {
    weak var textView: NSTextView?
    var onChange: (() -> Void)?

    nonisolated static let baseSize: CGFloat = 14
    static var baseFont: NSFont { NSFont.systemFont(ofSize: baseSize) }

    var attributedText: NSAttributedString { textView?.attributedString() ?? NSAttributedString() }
    var plainText: String { attributedText.string }

    var selectedText: String {
        guard let tv = textView else { return "" }
        let range = tv.selectedRange()
        guard range.length > 0 else { return "" }
        return (tv.string as NSString).substring(with: range)
    }

    var rtfData: Data? {
        let s = attributedText
        return try? s.data(from: NSRange(location: 0, length: s.length),
                           documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    /// HTML for the message, or nil when the text has no formatting worth sending.
    /// HTML for the message. With `always` (the default compose format) every non-empty message
    /// gets HTML; otherwise only formatted text does.
    func html(always: Bool) -> String? { HTMLExporter.html(from: attributedText, always: always) }

    // MARK: Editing

    private func changeSelection(_ change: (NSTextStorage, NSRange) -> Void) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = tv.selectedRange()
        guard range.length > 0 else {
            // No selection: apply to what's typed next.
            let probe = NSMutableAttributedString(string: " ", attributes: tv.typingAttributes)
            change(NSTextStorage(attributedString: probe), NSRange(location: 0, length: 1))
            return
        }
        guard tv.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        change(storage, range)
        storage.endEditing()
        tv.didChangeText()
        onChange?()
    }

    private func updateTyping(_ key: NSAttributedString.Key, _ value: Any?) {
        guard let tv = textView else { return }
        var attrs = tv.typingAttributes
        attrs[key] = value
        tv.typingAttributes = attrs
    }

    func toggleTrait(_ trait: NSFontTraitMask) {
        guard let tv = textView else { return }
        let fm = NSFontManager.shared
        let range = tv.selectedRange()
        if range.length == 0 {
            let font = (tv.typingAttributes[.font] as? NSFont) ?? Self.baseFont
            let has = fm.traits(of: font).contains(trait)
            updateTyping(.font, has ? fm.convert(font, toNotHaveTrait: trait) : fm.convert(font, toHaveTrait: trait))
            return
        }
        changeSelection { storage, range in
            var allHave = true
            storage.enumerateAttribute(.font, in: range) { value, _, _ in
                if !fm.traits(of: (value as? NSFont) ?? Self.baseFont).contains(trait) { allHave = false }
            }
            storage.enumerateAttribute(.font, in: range) { value, sub, _ in
                let font = (value as? NSFont) ?? Self.baseFont
                storage.addAttribute(.font, value: allHave ? fm.convert(font, toNotHaveTrait: trait)
                                                           : fm.convert(font, toHaveTrait: trait), range: sub)
            }
        }
    }

    func toggle(_ key: NSAttributedString.Key) {
        guard let tv = textView else { return }
        let range = tv.selectedRange()
        if range.length == 0 {
            let on = (tv.typingAttributes[key] as? Int ?? 0) != 0
            updateTyping(key, on ? nil : NSUnderlineStyle.single.rawValue)
            return
        }
        changeSelection { storage, range in
            var allOn = true
            storage.enumerateAttribute(key, in: range) { value, _, _ in if (value as? Int ?? 0) == 0 { allOn = false } }
            if allOn { storage.removeAttribute(key, range: range) }
            else { storage.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range) }
        }
    }

    func adjustSize(by delta: CGFloat) {
        guard let tv = textView else { return }
        let fm = NSFontManager.shared
        if tv.selectedRange().length == 0 {
            let font = (tv.typingAttributes[.font] as? NSFont) ?? Self.baseFont
            updateTyping(.font, fm.convert(font, toSize: max(9, min(48, font.pointSize + delta))))
            return
        }
        changeSelection { storage, range in
            storage.enumerateAttribute(.font, in: range) { value, sub, _ in
                let font = (value as? NSFont) ?? Self.baseFont
                storage.addAttribute(.font, value: fm.convert(font, toSize: max(9, min(48, font.pointSize + delta))), range: sub)
            }
        }
    }

    func setColor(_ color: NSColor?) {
        guard let tv = textView else { return }
        if tv.selectedRange().length == 0 { updateTyping(.foregroundColor, color); return }
        changeSelection { storage, range in
            if let color { storage.addAttribute(.foregroundColor, value: color, range: range) }
            else { storage.removeAttribute(.foregroundColor, range: range) }
        }
    }

    func setLink(_ url: URL?) {
        changeSelection { storage, range in
            if let url { storage.addAttribute(.link, value: url, range: range) }
            else { storage.removeAttribute(.link, range: range) }
        }
    }

    func clearFormatting() {
        changeSelection { storage, range in
            storage.setAttributes([.font: Self.baseFont, .foregroundColor: NSColor.textColor], range: range)
        }
    }

    /// Bulleted, numbered or quoted lines: changes the selected paragraphs.
    enum LineStyle { case bullets, numbers, quote }

    func applyLineStyle(_ style: LineStyle) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let ns = tv.string as NSString
        let paragraphs = ns.paragraphRange(for: tv.selectedRange())
        guard tv.shouldChangeText(in: paragraphs, replacementString: nil) else { return }
        let lines = ns.substring(with: paragraphs).components(separatedBy: "\n")
        let markerPattern = #"^(• |\d+\. )"#
        let alreadyStyled = lines.filter { !$0.isEmpty }.allSatisfy { line in
            switch style {
            case .bullets: return line.hasPrefix("• ")
            case .numbers: return line.range(of: #"^\d+\. "#, options: .regularExpression) != nil
            case .quote: return false
            }
        }
        storage.beginEditing()
        if style == .quote {
            let para = NSMutableParagraphStyle()
            let current = storage.attribute(.paragraphStyle, at: paragraphs.location, effectiveRange: nil) as? NSParagraphStyle
            let quoted = (current?.headIndent ?? 0) > 0
            para.headIndent = quoted ? 0 : 24
            para.firstLineHeadIndent = quoted ? 0 : 24
            storage.addAttribute(.paragraphStyle, value: para, range: paragraphs)
            if quoted { storage.removeAttribute(.foregroundColor, range: paragraphs) }
            else { storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: paragraphs) }
        } else {
            var number = 0
            let rewritten = lines.map { line -> String in
                guard !line.isEmpty else { return line }
                let bare = line.replacingOccurrences(of: markerPattern, with: "", options: .regularExpression)
                if alreadyStyled { return bare }
                number += 1
                return (style == .bullets ? "• " : "\(number). ") + bare
            }.joined(separator: "\n")
            let attrs = storage.attributes(at: paragraphs.location, effectiveRange: nil)
            storage.replaceCharacters(in: paragraphs, with: NSAttributedString(string: rewritten, attributes: attrs))
        }
        storage.endEditing()
        tv.didChangeText()
        onChange?()
    }

    /// Inserts text at the cursor (emoji, AI drafts).
    func insert(_ text: String) {
        guard let tv = textView else { return }
        tv.insertText(text, replacementRange: tv.selectedRange())
        tv.window?.makeFirstResponder(tv)
        onChange?()
    }

    /// Replaces the selection, or everything when nothing is selected (AI rewrite). Undoable.
    func replaceSelectionOrAll(with text: String) {
        guard let tv = textView else { return }
        let range = tv.selectedRange().length > 0 ? tv.selectedRange() : NSRange(location: 0, length: (tv.string as NSString).length)
        tv.insertText(text, replacementRange: range)
        onChange?()
    }

    /// Replaces one exact piece of text (used to swap signatures when the From address changes).
    @discardableResult
    func replaceFirst(_ old: String, with new: String) -> Bool {
        guard let tv = textView, !old.isEmpty else { return false }
        let range = (tv.string as NSString).range(of: old)
        guard range.location != NSNotFound else { return false }
        tv.insertText(new, replacementRange: range)
        onChange?()
        return true
    }
}

/// The compose body: a native rich-text view with spelling checks and undo.
struct RichTextEditor: NSViewRepresentable {
    let controller: RichTextController
    let initialRTF: Data?
    let initialText: String
    /// Files dropped on the message body become attachments instead of text.
    var onFileDrop: ([URL]) -> Void = { _ in }
    /// True while files are dragged over the body, so the window can show where they'll go.
    var onFileDragTargeted: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> NSScrollView {
        // Apple's recipe for a text view in a scroll view: start the text at the scroll view's
        // content size, so resizing keeps the two the same width and lines wrap at the window's
        // edge. (Starting it at a fixed width left it that much wider than the window: lines ran
        // off the right and typing scrolled the text sideways.) AttachingTextView also re-fits
        // itself on every resize.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        let size = scroll.contentSize
        let tv = AttachingTextView(frame: NSRect(origin: .zero, size: size))
        tv.minSize = NSSize(width: 0, height: size.height)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.containerSize = NSSize(width: size.width, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv
        tv.onFileDrop = onFileDrop
        tv.onFileDragTargeted = onFileDragTargeted
        tv.isRichText = true
        tv.allowsUndo = true
        tv.importsGraphics = false
        tv.usesFindBar = true
        tv.isContinuousSpellCheckingEnabled = true
        tv.isAutomaticLinkDetectionEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.textContainerInset = NSSize(width: 12, height: 10)
        tv.font = RichTextController.baseFont
        tv.drawsBackground = false
        scroll.drawsBackground = false
        tv.typingAttributes = [.font: RichTextController.baseFont, .foregroundColor: NSColor.textColor]
        if let rtf = initialRTF, let attributed = NSAttributedString(rtf: rtf, documentAttributes: nil) {
            // RTF stores the text color as a fixed color, so a draft saved in dark mode would
            // reopen as white on white in light mode. Use the live text color instead.
            tv.textStorage?.setAttributedString(PastedText.normalize(attributed, baseSize: RichTextController.baseSize,
                                                                     keepParagraphStyles: true))
        } else {
            tv.string = initialText
            tv.textStorage?.addAttributes([.font: RichTextController.baseFont, .foregroundColor: NSColor.textColor],
                                          range: NSRange(location: 0, length: (initialText as NSString).length))
        }
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.delegate = context.coordinator
        controller.textView = tv
        tv.setAccessibilityLabel("Message body")
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        controller.textView = view.documentView as? NSTextView
        if let tv = view.documentView as? AttachingTextView {
            tv.onFileDrop = onFileDrop
            tv.onFileDragTargeted = onFileDragTargeted
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(controller) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let controller: RichTextController
        init(_ c: RichTextController) { controller = c }
        func textDidChange(_ notification: Notification) {
            MainActor.assumeIsolated { controller.onChange?() }
        }
    }
}

/// Converts the editor's text to small, inline-styled HTML that mail clients render reliably.
/// Only formatting the toolbar can produce is exported; there are no external resources.
enum HTMLExporter {
    static func html(from text: NSAttributedString, always: Bool = false) -> String? {
        guard text.length > 0, always || hasFormatting(text) else { return nil }
        guard !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var out = "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.5\">"
        let ns = text.string as NSString
        var location = 0
        while location < ns.length {
            let paraRange = ns.paragraphRange(for: NSRange(location: location, length: 0))
            let para = text.attributedSubstring(from: paraRange)
            let style = para.length > 0 ? para.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
            let quoted = (style?.headIndent ?? 0) > 0
            out += quoted ? "<blockquote style=\"margin:0 0 0 12px;padding-left:10px;border-left:3px solid #ccc;color:#555\">" : "<div>"
            var lineHTML = ""
            para.enumerateAttributes(in: NSRange(location: 0, length: para.length)) { attrs, range, _ in
                var piece = escape((para.string as NSString).substring(with: range).replacingOccurrences(of: "\n", with: ""))
                guard !piece.isEmpty else { return }
                let font = attrs[.font] as? NSFont
                let traits = font.map { NSFontManager.shared.traits(of: $0) } ?? []
                if traits.contains(.boldFontMask) { piece = "<b>\(piece)</b>" }
                if traits.contains(.italicFontMask) { piece = "<i>\(piece)</i>" }
                if (attrs[.underlineStyle] as? Int ?? 0) != 0 { piece = "<u>\(piece)</u>" }
                if (attrs[.strikethroughStyle] as? Int ?? 0) != 0 { piece = "<s>\(piece)</s>" }
                var css: [String] = []
                if let font, abs(font.pointSize - RichTextController.baseSize) > 0.5 { css.append("font-size:\(Int(font.pointSize))px") }
                if let color = attrs[.foregroundColor] as? NSColor, !quoted, let hex = hex(color) { css.append("color:\(hex)") }
                if !css.isEmpty { piece = "<span style=\"\(css.joined(separator: ";"))\">\(piece)</span>" }
                if let link = (attrs[.link] as? URL) ?? (attrs[.link] as? String).flatMap(URL.init(string:)),
                   ["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                    piece = "<a href=\"\(escape(link.absoluteString))\">\(piece)</a>"
                }
                lineHTML += piece
            }
            out += lineHTML.isEmpty ? "<br>" : lineHTML
            out += quoted ? "</blockquote>" : "</div>"
            location = NSMaxRange(paraRange)
        }
        return out + "</div>"
    }

    static func hasFormatting(_ text: NSAttributedString) -> Bool {
        var found = false
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, _, stop in
            if let font = attrs[.font] as? NSFont {
                let traits = NSFontManager.shared.traits(of: font)
                if traits.contains(.boldFontMask) || traits.contains(.italicFontMask)
                    || abs(font.pointSize - RichTextController.baseSize) > 0.5 { found = true }
            }
            if (attrs[.underlineStyle] as? Int ?? 0) != 0 || (attrs[.strikethroughStyle] as? Int ?? 0) != 0 { found = true }
            if attrs[.link] != nil { found = true }
            if let color = attrs[.foregroundColor] as? NSColor, color != NSColor.textColor { found = true }
            if let p = attrs[.paragraphStyle] as? NSParagraphStyle, p.headIndent > 0 { found = true }
            if found { stop.pointee = true }
        }
        return found
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func hex(_ color: NSColor) -> String? {
        guard color != NSColor.textColor, let c = color.usingColorSpace(.sRGB) else { return nil }
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

/// A text view that hands dropped files to the compose window as attachments. A plain
/// NSTextView would paste a file's path or icon into the message instead.
final class AttachingTextView: NSTextView {
    var onFileDrop: ([URL]) -> Void = { _ in }
    var onFileDragTargeted: (Bool) -> Void = { _ in }

    private static let fileOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    /// Keep the text exactly as wide as the visible area, so lines wrap at the window's edge and
    /// the text never scrolls sideways, and at least as tall, so a click or a file drop anywhere
    /// in the body lands in the text.
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        fitToClipView()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        fitToClipView()
    }

    private func fitToClipView() {
        guard let clip = superview as? NSClipView else { return }
        let visible = clip.bounds.size
        if minSize.height != visible.height { minSize = NSSize(width: 0, height: visible.height) }
        if frame.width != visible.width { setFrameSize(NSSize(width: visible.width, height: frame.height)) }
        // Height: the text's own height, but never less than the visible area.
        sizeToFit()
    }

    private static let webArchive = NSPasteboard.PasteboardType("Apple Web Archive pasteboard type")
    private static let flatRTFD = NSPasteboard.PasteboardType("NeXT RTFD pasteboard type")
    private static let legacyHTML = NSPasteboard.PasteboardType("Apple HTML pasteboard type")

    /// Rich text pasted or dragged in from elsewhere brings its own ink color (usually black),
    /// highlight and font. Clean it so it matches the message (see PastedText).
    override func paste(_ sender: Any?) {
        let pboard = NSPasteboard.general
        if isRichText, isEditable, let type = pboard.availableType(from: Self.richTypes),
           insertCleaned(from: pboard, type: type) { return }
        super.paste(sender)
    }

    override func readSelection(from pboard: NSPasteboard) -> Bool {
        if isRichText, let type = pboard.availableType(from: Self.richTypes), insertCleaned(from: pboard, type: type) { return true }
        return super.readSelection(from: pboard)
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if isRichText, insertCleaned(from: pboard, type: type) { return true }
        return super.readSelection(from: pboard, type: type)
    }

    /// Richest first, as AppKit prefers them.
    private static let richTypes: [NSPasteboard.PasteboardType] = [.rtfd, flatRTFD, webArchive, .rtf, .html, legacyHTML]

    private func insertCleaned(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let attributed = Self.richText(from: pboard, type: type) else { return false }
        let text = NSMutableAttributedString(attributedString: PastedText.normalize(attributed, baseSize: RichTextController.baseSize))
        // Pictures aren't pasted into the message (importsGraphics is off); drop their placeholders.
        text.mutableString.replaceOccurrences(of: "\u{FFFC}", with: "", options: [],
                                              range: NSRange(location: 0, length: text.length))
        let range = rangeForUserTextChange
        guard range.location != NSNotFound, shouldChangeText(in: range, replacementString: text.string) else { return false }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    private static func richText(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> NSAttributedString? {
        let kind: NSAttributedString.DocumentType
        switch type {
        case .rtf: kind = .rtf
        case .rtfd, flatRTFD: kind = .rtfd
        case .html, legacyHTML: kind = .html
        case webArchive: kind = .webArchive
        default: return nil
        }
        guard let data = pboard.data(forType: type) else { return nil }
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: kind]
        if kind == .html { options[.characterEncoding] = String.Encoding.utf8.rawValue }
        return try? NSAttributedString(data: data, options: options, documentAttributes: nil)
    }

    private func files(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: Self.fileOptions) as? [URL]) ?? []
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        if !types.contains(.fileURL) { types.append(.fileURL) }
        return types
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !files(sender).isEmpty { onFileDragTargeted(true); return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !files(sender).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onFileDragTargeted(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        onFileDragTargeted(false)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onFileDrop(urls)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        onFileDragTargeted(false)
        if let sender, !files(sender).isEmpty { return }
        super.concludeDragOperation(sender)
    }
}
