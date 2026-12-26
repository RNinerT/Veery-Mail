import Foundation

/// The message being forwarded, kept apart from what the user types so its HTML goes out as
/// the sender wrote it (layout, images, links) instead of being flattened to plain text.
public struct ForwardedOriginal: Codable, Equatable, Hashable, Sendable {
    /// "From", "Date", "Subject", "To", "Cc" lines, in order; empty values are left out.
    public var headers: [Line]
    /// The original's HTML as a fragment (no document wrapper, scripts removed); nil when it had none.
    public var html: String?
    /// The original's plain text, for the plain-text part and for mail with no HTML.
    public var text: String
    /// Images the HTML shows inline (cid: links), sent along so they still appear.
    public var inlineImages: [OutgoingAttachment]

    public struct Line: Codable, Equatable, Hashable, Sendable {
        public var label: String
        public var value: String
        public init(_ label: String, _ value: String) { self.label = label; self.value = value }
    }

    public init(headers: [Line], html: String?, text: String, inlineImages: [OutgoingAttachment] = []) {
        self.headers = headers.filter { !$0.value.isEmpty }
        self.html = html.map(Self.fragment)
        self.text = text
        self.inlineImages = inlineImages
    }

    public static let separator = "---------- Forwarded message ----------"

    public var headerText: String {
        ([Self.separator] + headers.map { "\($0.label): \($0.value)" }).joined(separator: "\n")
    }

    /// The plain-text part: what the user typed, then the forwarded message.
    public func plainBody(userText: String) -> String {
        "\(userText)\n\n\(headerText)\n\n\(text)"
    }

    /// The HTML part: the user's formatted text (or their plain text, escaped), then the
    /// forwarded header and the original HTML unchanged.
    public func htmlBody(userHTML: String?, userText: String) -> String {
        let mine = userHTML ?? "<div style=\"white-space:pre-wrap\">\(userText.htmlEscaped)</div>"
        let rows = headers.map { "<b>\($0.label.htmlEscaped):</b> \($0.value.htmlEscaped)<br>" }.joined()
        let header = "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:13px;color:#555\">"
            + "\(Self.separator)<br>\(rows)</div><br>"
        let original = html ?? "<div style=\"white-space:pre-wrap\">\(text.htmlEscaped)</div>"
        return "\(mine)\(Self.htmlMarker)\(header)\(original)</div>"
    }

    /// Where the forwarded part starts in the HTML Veery Mail sends and saves.
    static let htmlMarker = "<br><div class=\"veery-forwarded\">"

    /// A saved forward split back into what the user wrote and the forwarded message, so a draft
    /// reopened from Drafts shows the original below the editor again. Nil when the draft isn't
    /// a forward written by Veery Mail.
    public struct Split: Equatable {
        public var userText: String
        public var userHTML: String?
        public var original: ForwardedOriginal
    }

    public static func split(text: String, html: String?, inlineImages: [OutgoingAttachment] = []) -> Split? {
        // Plain-text part: "<user text>\n\n<separator>\n<header lines>\n\n<original text>".
        guard let sep = text.range(of: "\n\n\(separator)\n", options: .backwards) else { return nil }
        let userText = String(text[..<sep.lowerBound])
        let rest = text[sep.upperBound...]
        let headerEnd = rest.range(of: "\n\n")
        let headerBlock = headerEnd.map { rest[..<$0.lowerBound] } ?? rest
        let originalText = headerEnd.map { String(rest[$0.upperBound...]) } ?? ""
        let headers = headerBlock.split(separator: "\n").compactMap { line -> Line? in
            guard let colon = line.range(of: ": ") else { return nil }
            return Line(String(line[..<colon.lowerBound]), String(line[colon.upperBound...]))
        }

        // HTML part: "<user html><marker><header div><br><original html></div>".
        var userHTML: String?
        var originalHTML: String?
        if let html, let marker = html.range(of: htmlMarker, options: .backwards) {
            userHTML = String(html[..<marker.lowerBound])
            var body = html[marker.upperBound...]
            if let headerClose = body.range(of: "</div><br>") { body = body[headerClose.upperBound...] }
            if body.hasSuffix("</div>") { body = body.dropLast("</div>".count) }
            let candidate = String(body)
            // A plain-text original was sent as escaped text; that isn't HTML to keep.
            let asText = "<div style=\"white-space:pre-wrap\">\(originalText.htmlEscaped)</div>"
            originalHTML = candidate == asText || candidate.isEmpty ? nil : candidate
            // The user wrote in plain text: their part was escaped text, not formatting.
            if userHTML == "<div style=\"white-space:pre-wrap\">\(userText.htmlEscaped)</div>" { userHTML = nil }
        }
        let shown = inlineImages.filter { a in
            guard let cid = a.cid else { return false }
            return originalHTML?.range(of: "cid:\(cid)", options: .caseInsensitive) != nil
        }
        return Split(userText: userText, userHTML: userHTML,
                     original: ForwardedOriginal(headers: headers, html: originalHTML, text: originalText,
                                                 inlineImages: shown))
    }

    /// Turns a full HTML document into a fragment that can sit inside another message:
    /// scripts, the doctype, <head> furniture (title, meta, base, link) and the html/body
    /// wrappers go; <style> blocks stay, and <body>'s attributes move to a <div>.
    public static func fragment(_ html: String) -> String {
        var s = html
        func remove(_ pattern: String) {
            s = s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        remove(#"<script\b[^>]*>[\s\S]*?</script\s*>"#)
        remove(#"<!DOCTYPE[^>]*>"#)
        remove(#"<title\b[^>]*>[\s\S]*?</title\s*>"#)
        remove(#"<(meta|base|link)\b[^>]*>"#)
        remove(#"</?(html|head)\b[^>]*>"#)
        s = s.replacingOccurrences(of: #"<body\b([^>]*)>"#, with: "<div$1>", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"</body\s*>"#, with: "</div>", options: [.regularExpression, .caseInsensitive])
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ForwardedOriginal {
    /// Builds the forwarded part from a message as the reader has it.
    public init(_ email: EmailDetail, dateText: String) {
        func names(_ list: [EmailAddress]?) -> String { (list ?? []).map(\.formatted).joined(separator: ", ") }
        let inline = (email.attachments ?? []).compactMap { part -> OutgoingAttachment? in
            guard let cid = part.cid, let blob = part.blobId else { return nil }
            return OutgoingAttachment(blobId: blob, name: part.name ?? "image", type: part.type,
                                      size: part.size ?? 0,
                                      cid: cid.trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        }
        let html = email.html
        // Only images the HTML actually shows; others are ordinary attachments.
        let shown = inline.filter { a in html?.range(of: "cid:\(a.cid ?? "")", options: .caseInsensitive) != nil }
        self.init(headers: [Line("From", names(email.from)), Line("Date", dateText),
                            Line("Subject", email.subject ?? ""), Line("To", names(email.to)),
                            Line("Cc", names(email.cc))],
                  html: html, text: email.plainTextFallbackForAI, inlineImages: shown)
    }
}
