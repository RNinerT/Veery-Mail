#if canImport(AppKit)
import AppKit

/// Reads back the HTML the compose editor writes, so a draft reopened from Drafts keeps its
/// bold, italics, underline, strikethrough, sizes, colors, links and quotes.
///
/// Only Veery Mail's own HTML is read this way: one wrapper <div>, then one <div> or
/// <blockquote> per paragraph holding <b>, <i>, <u>, <s>, <span style> and <a href>. Anything
/// else (a draft started in another app) returns nil and the plain text is used, as before.
public enum DraftHTML {
    /// The editor's wrapper; its presence marks HTML this type can read.
    public static let wrapperStart =
        "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.5\">"
    public static let quoteStart =
        "<blockquote style=\"margin:0 0 0 12px;padding-left:10px;border-left:3px solid #ccc;color:#555\">"
    /// Indent the editor gives quoted paragraphs.
    public static let quoteIndent: CGFloat = 24

    public static func attributedString(from html: String, baseSize: CGFloat) -> NSAttributedString? {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(wrapperStart) else { return nil }

        struct Style {
            var bold = false, italic = false, underline = false, strike = false
            var size: CGFloat?
            var color: NSColor?
            var link: URL?
        }
        let out = NSMutableAttributedString()
        var stack: [(tag: String, style: Style)] = []
        var style = Style()
        var containers = 0          // open <div>/<blockquote>; 1 is the wrapper, 2 a paragraph
        var quoted = false
        var paragraphStart = 0
        var paragraphs = 0

        func attributes(_ s: Style) -> [NSAttributedString.Key: Any] {
            let fm = NSFontManager.shared
            var font = NSFont.systemFont(ofSize: s.size ?? baseSize)
            if s.bold { font = fm.convert(font, toHaveTrait: .boldFontMask) }
            if s.italic { font = fm.convert(font, toHaveTrait: .italicFontMask) }
            var a: [NSAttributedString.Key: Any] = [.font: font]
            if s.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if s.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let c = s.color { a[.foregroundColor] = c }
            if let l = s.link { a[.link] = l }
            return a
        }

        func endParagraph() {
            if quoted, out.length > paragraphStart {
                let p = NSMutableParagraphStyle()
                p.headIndent = quoteIndent
                p.firstLineHeadIndent = quoteIndent
                out.addAttribute(.paragraphStyle, value: p,
                                 range: NSRange(location: paragraphStart, length: out.length - paragraphStart))
            }
        }

        let token = try! NSRegularExpression(pattern: #"<(/?)([a-zA-Z]+)([^>]*)>|[^<]+"#)
        let ns = trimmed as NSString
        for match in token.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
            guard match.range(at: 2).location != NSNotFound else {
                // Text. The exporter writes each paragraph's text without its line break.
                let text = decodeEntities(ns.substring(with: match.range))
                if containers >= 2 { out.append(NSAttributedString(string: text, attributes: attributes(style))) }
                continue
            }
            let closing = ns.substring(with: match.range(at: 1)) == "/"
            let tag = ns.substring(with: match.range(at: 2)).lowercased()
            let attrs = ns.substring(with: match.range(at: 3))
            switch tag {
            case "div", "blockquote":
                if closing {
                    if containers == 2 { endParagraph() }
                    containers -= 1
                } else {
                    containers += 1
                    if containers == 2 {
                        if paragraphs > 0 {
                            // The break belongs to the paragraph before, like the editor's "\n".
                            out.append(NSAttributedString(string: "\n", attributes: attributes(Style())))
                        }
                        paragraphs += 1
                        paragraphStart = out.length
                        quoted = tag == "blockquote"
                        style = Style()
                        stack = []
                    }
                }
            case "br":
                break   // an empty paragraph: nothing to add beyond its line break
            case "b", "i", "u", "s", "span", "a":
                if closing {
                    if let i = stack.lastIndex(where: { $0.tag == tag }) {
                        style = stack[i].style
                        stack.removeSubrange(i...)
                    }
                } else {
                    stack.append((tag, style))
                    switch tag {
                    case "b": style.bold = true
                    case "i": style.italic = true
                    case "u": style.underline = true
                    case "s": style.strike = true
                    case "a": style.link = attribute("href", in: attrs).map(decodeEntities).flatMap(URL.init(string:))
                    default:
                        let css = attribute("style", in: attrs) ?? ""
                        if let px = cssValue("font-size", in: css).flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }) {
                            style.size = CGFloat(px)
                        }
                        if let hex = cssValue("color", in: css) { style.color = color(hex: hex) }
                    }
                }
            default:
                return nil   // not the editor's HTML
            }
        }
        if paragraphs > 0, containers == 2 { endParagraph() }
        return out
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        guard let r = tag.range(of: #"\b\#(name)="([^"]*)""#, options: .regularExpression) else { return nil }
        let full = String(tag[r])
        return String(full.dropFirst(name.count + 2).dropLast())
    }

    static func cssValue(_ property: String, in css: String) -> String? {
        for part in css.split(separator: ";") {
            let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].lowercased() == property { return kv[1] }
        }
        return nil
    }

    static func color(hex: String) -> NSColor? {
        let h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}").replacingOccurrences(of: "&amp;", with: "&")
    }
}
#endif
