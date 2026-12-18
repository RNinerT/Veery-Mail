import AppKit
import XCTest
@testable import VeeryMailCore

@MainActor
final class PastedTextTests: XCTestCase {
    private func html(_ body: String) throws -> NSAttributedString {
        let data = Data("<html><body style=\"font-family:Times;color:#000;background:#fff\">\(body)</body></html>".utf8)
        return try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                            .characterEncoding: String.Encoding.utf8.rawValue],
                                      documentAttributes: nil)
    }

    private func attributes(of word: String, in text: NSAttributedString) -> [NSAttributedString.Key: Any] {
        let range = (text.string as NSString).range(of: word)
        XCTAssertNotEqual(range.location, NSNotFound, "\(word) missing from \(text.string)")
        return text.attributes(at: range.location, effectiveRange: nil)
    }

    func testBlackInkAndHighlightBecomeTheEditorsTextColor() throws {
        let source = try html("<p style=\"background:#ffffff\">Plain words</p>")
        let clean = PastedText.normalize(source, baseSize: 14)
        let attrs = attributes(of: "Plain", in: clean)
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor.textColor)
        XCTAssertNil(attrs[.backgroundColor])
        let font = try XCTUnwrap(attrs[.font] as? NSFont)
        XCTAssertEqual(font.pointSize, 14)
        XCTAssertEqual(font.familyName, NSFont.systemFont(ofSize: 14).familyName)
    }

    func testKeepsBoldItalicStrikeLinksAndRealColors() throws {
        let source = try html("""
        <p><b>Strong</b> <i>Slanted</i> <s>Gone</s> <span style="color:#d00000">Warning</span> \
        <span style="color:#777777">Grey</span> <a href="https://example.com">Site</a></p>
        """)
        let clean = PastedText.normalize(source, baseSize: 14)
        let fm = NSFontManager.shared
        XCTAssertTrue(fm.traits(of: try XCTUnwrap(attributes(of: "Strong", in: clean)[.font] as? NSFont)).contains(.boldFontMask))
        XCTAssertTrue(fm.traits(of: try XCTUnwrap(attributes(of: "Slanted", in: clean)[.font] as? NSFont)).contains(.italicFontMask))
        XCTAssertNotNil(attributes(of: "Gone", in: clean)[.strikethroughStyle])
        XCTAssertTrue(PastedText.isDistinctColor(try XCTUnwrap(attributes(of: "Warning", in: clean)[.foregroundColor] as? NSColor)))
        XCTAssertEqual(attributes(of: "Grey", in: clean)[.foregroundColor] as? NSColor, NSColor.textColor)
        let site = attributes(of: "Site", in: clean)
        XCTAssertNotNil(site[.link])
        XCTAssertEqual(site[.foregroundColor] as? NSColor, NSColor.textColor)
    }

    func testListsBecomePlainMarkersAndAreNotSentAsQuotes() throws {
        let source = try html("<ul><li>Apples</li><li>Pears</li></ul><ol><li>First</li><li>Second</li></ol>")
        let clean = PastedText.normalize(source, baseSize: 14)
        let lines = clean.string.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertTrue(lines.contains("• Apples"), "\(lines)")
        XCTAssertTrue(lines.contains("• Pears"), "\(lines)")
        XCTAssertTrue(lines.contains("1. First"), "\(lines)")
        XCTAssertTrue(lines.contains("2. Second"), "\(lines)")
        var indented = false
        clean.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: clean.length)) { value, _, _ in
            if let p = value as? NSParagraphStyle, p.headIndent > 0 { indented = true }
        }
        XCTAssertFalse(indented)
    }

    func testHeadingsKeepTheirSizeAndBodyTextUsesTheEditorSize() throws {
        let source = try html("<h1>Title</h1><p style=\"font-size:10px\">Small</p>")
        let clean = PastedText.normalize(source, baseSize: 14)
        XCTAssertGreaterThan(try XCTUnwrap(attributes(of: "Title", in: clean)[.font] as? NSFont).pointSize, 16)
        XCTAssertEqual(try XCTUnwrap(attributes(of: "Small", in: clean)[.font] as? NSFont).pointSize, 14)
    }

    func testReopenedDraftKeepsQuotesButDropsFixedInk() {
        let quote = NSMutableParagraphStyle()
        quote.headIndent = 24
        quote.firstLineHeadIndent = 24
        let draft = NSMutableAttributedString(string: "Hello\n", attributes: [.font: NSFont.systemFont(ofSize: 14),
                                                                         .foregroundColor: NSColor.white])
        draft.append(NSAttributedString(string: "Quoted", attributes: [.font: NSFont.systemFont(ofSize: 14),
                                                                        .foregroundColor: NSColor.gray,
                                                                        .paragraphStyle: quote]))
        let clean = PastedText.normalize(draft, baseSize: 14, keepParagraphStyles: true)
        XCTAssertEqual(attributes(of: "Hello", in: clean)[.foregroundColor] as? NSColor, NSColor.textColor)
        let quoted = attributes(of: "Quoted", in: clean)
        XCTAssertEqual(quoted[.foregroundColor] as? NSColor, NSColor.secondaryLabelColor)
        XCTAssertEqual((quoted[.paragraphStyle] as? NSParagraphStyle)?.headIndent, 24)
    }

    func testParagraphGapsBecomeBlankLines() throws {
        let source = try html("<p>One</p><p>Two</p><ul><li>A</li><li>B</li></ul><p>Three</p>")
        let clean = PastedText.normalize(source, baseSize: 14).string
        XCTAssertTrue(clean.hasPrefix("One\n\nTwo\n"), clean.debugDescription)
        XCTAssertTrue(clean.contains("• A\n• B\n\nThree"), clean.debugDescription)
        XCTAssertFalse(clean.contains("\n\n\n"), clean.debugDescription)
    }

    func testDistinctColors() {
        XCTAssertFalse(PastedText.isDistinctColor(.black))
        XCTAssertFalse(PastedText.isDistinctColor(.white))
        XCTAssertFalse(PastedText.isDistinctColor(NSColor(srgbRed: 0.2, green: 0.2, blue: 0.22, alpha: 1)))
        XCTAssertTrue(PastedText.isDistinctColor(.systemRed))
        XCTAssertTrue(PastedText.isDistinctColor(NSColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1)))
    }
}
