import XCTest
@testable import VeeryMailCore

final class ForwardingTests: XCTestCase {
    func testFragmentDropsDocumentWrapperAndScriptsButKeepsStyles() {
        let doc = """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Deal</title>
        <style>.btn{color:red}</style><script>alert(1)</script></head>
        <body style="margin:0" bgcolor="#fff"><table><tr><td class="btn">Hi</td></tr></table>
        <SCRIPT type="text/javascript">evil()</SCRIPT></body></html>
        """
        let f = ForwardedOriginal.fragment(doc)
        XCTAssertFalse(f.lowercased().contains("<script"))
        XCTAssertFalse(f.contains("alert(1)"))
        XCTAssertFalse(f.contains("evil()"))
        XCTAssertFalse(f.lowercased().contains("<html"))
        XCTAssertFalse(f.lowercased().contains("<head"))
        XCTAssertFalse(f.lowercased().contains("<body"))
        XCTAssertFalse(f.contains("<title>"))
        XCTAssertTrue(f.contains("<style>.btn{color:red}</style>"))
        XCTAssertTrue(f.contains(##"<div style="margin:0" bgcolor="#fff">"##))
        XCTAssertTrue(f.contains(#"<td class="btn">Hi</td>"#))
        XCTAssertTrue(f.hasSuffix("</div>"))
    }

    func testHTMLBodyKeepsTheOriginalHTMLBelowTheUsersText() {
        let original = ForwardedOriginal(headers: [.init("From", "Ann <ann@example.com>"), .init("Cc", ""),
                                                   .init("Subject", "Plans & more")],
                                         html: "<p style=\"color:blue\">See <a href=\"https://x.example\">this</a></p>",
                                         text: "See this")
        XCTAssertEqual(original.headers.map(\.label), ["From", "Subject"], "empty header lines are left out")
        let html = original.htmlBody(userHTML: "<div>FYI</div>", userText: "FYI")
        XCTAssertTrue(html.hasPrefix("<div>FYI</div>"))
        XCTAssertTrue(html.contains("<p style=\"color:blue\">See <a href=\"https://x.example\">this</a></p>"))
        XCTAssertTrue(html.contains("Ann &lt;ann@example.com&gt;"))
        XCTAssertTrue(html.contains("Plans &amp; more"))
        XCTAssertLessThan(html.range(of: "FYI")!.lowerBound, html.range(of: "Forwarded message")!.lowerBound)
        XCTAssertLessThan(html.range(of: "Forwarded message")!.lowerBound, html.range(of: "color:blue")!.lowerBound)

        let plain = original.plainBody(userText: "FYI")
        XCTAssertEqual(plain, "FYI\n\n---------- Forwarded message ----------\nFrom: Ann <ann@example.com>\nSubject: Plans & more\n\nSee this")
    }

    func testPlainTextUserAndPlainTextOriginalAreEscaped() {
        let original = ForwardedOriginal(headers: [.init("From", "a@example.com")], html: nil, text: "1 < 2")
        let html = original.htmlBody(userHTML: nil, userText: "x & y")
        XCTAssertTrue(html.contains("x &amp; y"))
        XCTAssertTrue(html.contains("1 &lt; 2"))
    }

    func testInitFromEmailKeepsOnlyInlineImagesTheHTMLShows() throws {
        let json = """
        {"id":"e1","threadId":"t1","mailboxIds":{"in":true},"keywords":{},
         "from":[{"name":"Ann","email":"ann@example.com"}],"to":[{"email":"me@example.com"}],
         "subject":"Photos","receivedAt":"2026-12-20T10:00:00Z",
         "htmlBody":[{"partId":"1","type":"text/html"}],"textBody":[{"partId":"2","type":"text/plain"}],
         "attachments":[{"blobId":"b1","type":"image/png","name":"logo.png","size":10,"cid":"<logo@x>","disposition":"inline"},
                        {"blobId":"b2","type":"image/png","name":"unused.png","size":10,"cid":"<unused@x>","disposition":"inline"},
                        {"blobId":"b3","type":"application/pdf","name":"a.pdf","size":10,"disposition":"attachment"}],
         "bodyValues":{"1":{"value":"<html><body><img src=\\"cid:logo@x\\"> Hello</body></html>"},"2":{"value":"Hello"}}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let email = try decoder.decode(EmailDetail.self, from: Data(json.utf8))
        let f = ForwardedOriginal(email, dateText: "Dec 20")
        XCTAssertEqual(f.inlineImages.map(\.blobId), ["b1"])
        XCTAssertEqual(f.inlineImages.first?.cid, "logo@x")
        XCTAssertEqual(f.html, #"<div><img src="cid:logo@x"> Hello</div>"#)
        XCTAssertEqual(f.headers.map(\.label), ["From", "Date", "Subject", "To"])
    }

    func testOutgoingEmailSendsInlineImagesInline() async throws {
        let (client, _) = try await makeClient { _ in [] }
        let m = OutgoingMessage(from: EmailAddress(email: "me@example.com"), to: [EmailAddress(email: "b@example.com")],
                                cc: [], bcc: [], subject: "Fwd: Photos", body: "x", htmlBody: "<img src=\"cid:logo@x\">",
                                attachments: [OutgoingAttachment(blobId: "b1", name: "logo.png", type: "image/png", size: 10, cid: "logo@x"),
                                              OutgoingAttachment(blobId: "b3", name: "a.pdf", type: "application/pdf", size: 10)])
        let email = client.emailObject(m, draftsId: "d")
        let parts = try XCTUnwrap(email["attachments"] as? [[String: Any]])
        XCTAssertEqual(parts[0]["disposition"] as? String, "inline")
        XCTAssertEqual(parts[0]["cid"] as? String, "logo@x")
        XCTAssertEqual(parts[1]["disposition"] as? String, "attachment")
        XCTAssertNil(parts[1]["cid"])
        XCTAssertNotNil(email["htmlBody"])
    }

    func testOlderSavedAttachmentsWithoutCidStillDecode() throws {
        let old = #"{"blobId":"b","name":"a.pdf","type":"application/pdf","size":3}"#
        let a = try JSONDecoder().decode(OutgoingAttachment.self, from: Data(old.utf8))
        XCTAssertNil(a.cid)
    }
}
