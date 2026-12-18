#if canImport(AppKit)
import AppKit

/// Cleans rich text that comes into the compose editor from outside (paste, drag, a reopened
/// draft) so it reads as part of the message: it takes the editor's own font and text color, and
/// keeps only the formatting the editor can make and send (bold, italic, underline, strikethrough,
/// larger sizes, real colors and links).
///
/// Without this, text copied from a web page or a document brings its own black ink, white
/// highlight and Times font, which is unreadable on the dark compose sheet.
public enum PastedText {
    /// Body text between these sizes is set to the editor's size; larger text keeps its size
    /// (headings), up to `maximumSize`.
    public static let bodySizeLimit: CGFloat = 16
    public static let maximumSize: CGFloat = 36

    /// - Parameters:
    ///   - baseSize: the editor's normal text size.
    ///   - textColor: the editor's text color (a dynamic color, so it follows light and dark mode).
    ///   - keepParagraphStyles: true for the editor's own saved drafts (their quotes are paragraph
    ///     indents); false for text from elsewhere, whose indents and list styles would otherwise be
    ///     sent as quotes. List markers from elsewhere become the editor's own "• " and "1. ".
    public static func normalize(_ text: NSAttributedString, baseSize: CGFloat, textColor: NSColor = .textColor,
                                 keepParagraphStyles: Bool = false) -> NSAttributedString {
        let source = keepParagraphStyles ? text : keepingParagraphGaps(rewritingListMarkers(text))
        let out = NSMutableAttributedString(string: source.string)
        let whole = NSRange(location: 0, length: source.length)
        let fm = NSFontManager.shared
        source.enumerateAttributes(in: whole) { attrs, range, _ in
            var clean: [NSAttributedString.Key: Any] = [:]

            let original = attrs[.font] as? NSFont
            let traits = original.map { fm.traits(of: $0) } ?? []
            var size = original?.pointSize ?? baseSize
            size = size <= bodySizeLimit ? baseSize : min(size, maximumSize)
            var font = NSFont.systemFont(ofSize: size)
            if traits.contains(.boldFontMask) { font = fm.convert(font, toHaveTrait: .boldFontMask) }
            if traits.contains(.italicFontMask) { font = fm.convert(font, toHaveTrait: .italicFontMask) }
            clean[.font] = font

            let link = attrs[.link]
            if let link { clean[.link] = link }
            if let color = attrs[.foregroundColor] as? NSColor, link == nil, isDistinctColor(color) {
                clean[.foregroundColor] = color
            } else {
                clean[.foregroundColor] = textColor
            }
            if link == nil, let u = attrs[.underlineStyle] as? Int, u != 0 { clean[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if let s = attrs[.strikethroughStyle] as? Int, s != 0 { clean[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if keepParagraphStyles, let p = attrs[.paragraphStyle] { clean[.paragraphStyle] = p }
            out.setAttributes(clean, range: range)
        }
        if keepParagraphStyles { recolorQuotes(out) }
        return out
    }

    /// A color worth keeping: clearly colored, not black, white or a gray (those are just the
    /// source's ink and would vanish on one of the two backgrounds).
    public static func isDistinctColor(_ color: NSColor) -> Bool {
        guard let c = color.usingColorSpace(.sRGB) else { return false }
        return c.saturationComponent >= 0.25 && c.brightnessComponent >= 0.25 && c.alphaComponent > 0.3
    }

    /// Lists from web pages and documents arrive as "\t•\tItem" (or "\t1.\tItem") with list
    /// paragraph styles. The editor writes lists as plain "• Item" / "1. Item" lines.
    static func rewritingListMarkers(_ text: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: text)
        let pattern = try! NSRegularExpression(pattern: #"^[ \t]*([•◦▪●○■\-–*]|\d+[.)]?|[a-zA-Z][.)])[ \t]+"#,
                                               options: [.anchorsMatchLines])
        var location = 0
        while location < out.length {
            let ns = out.string as NSString
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            let style = out.attribute(.paragraphStyle, at: para.location, effectiveRange: nil) as? NSParagraphStyle
            let isList = !(style?.textLists.isEmpty ?? true)
            var length = para.length
            if isList, let match = pattern.firstMatch(in: out.string, range: para) {
                var marker = ns.substring(with: match.range(at: 1))
                if marker.allSatisfy(\.isNumber) { marker += "." }  // AppKit imports "1." as "1"
                else if marker.count == 1, !(marker.first?.isLetter ?? false) { marker = "•" }
                let depth = max(0, (style?.textLists.count ?? 1) - 1)
                let replacement = String(repeating: "    ", count: depth) + marker + " "
                let attrs = out.attributes(at: match.range.location, effectiveRange: nil)
                out.replaceCharacters(in: match.range, with: NSAttributedString(string: replacement, attributes: attrs))
                length += (replacement as NSString).length - match.range.length
            }
            location = para.location + max(length, 1)
        }
        return out
    }

    /// Web pages and documents space paragraphs with paragraph spacing, which is dropped with the
    /// rest of their paragraph styles. Keep the gap as a blank line (between list items, none).
    static func keepingParagraphGaps(_ text: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: text)
        var location = 0
        while location < out.length {
            let ns = out.string as NSString
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            var end = NSMaxRange(para)
            let style = out.attribute(.paragraphStyle, at: para.location, effectiveRange: nil) as? NSParagraphStyle
            let next = end < ns.length ? ns.paragraphRange(for: NSRange(location: end, length: 0)) : nil
            let nextIsBlank = next.map { ns.substring(with: $0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
            let isList = !(style?.textLists.isEmpty ?? true)
            let nextStyle = next.flatMap { out.attribute(.paragraphStyle, at: $0.location, effectiveRange: nil) as? NSParagraphStyle }
            let nextIsList = !(nextStyle?.textLists.isEmpty ?? true)
            // A gap after a spaced paragraph, and after the last item of a list.
            let wantsGap = isList ? !nextIsList : (style?.paragraphSpacing ?? 0) > 0
            let isBlank = ns.substring(with: para).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if wantsGap, !isBlank, next != nil, !nextIsBlank,
               ns.substring(with: para).hasSuffix("\n") {
                let attrs = out.attributes(at: end - 1, effectiveRange: nil)
                out.insert(NSAttributedString(string: "\n", attributes: attrs), at: end)
                end += 1
            }
            location = max(end, para.location + 1)
        }
        return out
    }

    /// Quoted paragraphs in the editor are gray; keep that after the fixed colors are dropped.
    private static func recolorQuotes(_ text: NSMutableAttributedString) {
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let p = value as? NSParagraphStyle, p.headIndent > 0 else { return }
            text.enumerateAttribute(.foregroundColor, in: range) { color, sub, _ in
                if (color as? NSColor) == .textColor { text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: sub) }
            }
        }
    }
}
#endif
