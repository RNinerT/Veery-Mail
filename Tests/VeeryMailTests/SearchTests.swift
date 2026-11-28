import XCTest
@testable import VeeryMailCore

final class SearchSyntaxTests: XCTestCase {
    let none: (String) -> String? = { _ in nil }

    func testExclusionBecomesNot() throws {
        let f = SearchQuery.parse("budget -draft -from:news@example.com").filter(defaultMailboxId: nil, resolveMailbox: none)
        let conditions = try XCTUnwrap(f["conditions"] as? [[String: Any]])
        XCTAssertTrue(conditions.contains { $0["text"] as? String == "budget" })
        let nots = conditions.filter { $0["operator"] as? String == "NOT" }
        XCTAssertEqual(nots.count, 2)
        XCTAssertTrue(nots.contains { ($0["conditions"] as? [[String: Any]])?.first?["from"] as? String == "news@example.com" })
        XCTAssertTrue(nots.contains { ($0["conditions"] as? [[String: Any]])?.first?["text"] as? String == "draft" })
    }

    func testOrJoinsNeighbours() throws {
        let q = SearchQuery.parse("from:ann OR from:bob invoice")
        XCTAssertEqual(q.anyOf.count, 1)
        XCTAssertEqual(q.anyOf[0].map(\.from), [["ann"], ["bob"]])
        XCTAssertEqual(q.text, ["invoice"])
        let f = q.filter(defaultMailboxId: nil, resolveMailbox: none)
        let conditions = try XCTUnwrap(f["conditions"] as? [[String: Any]])
        let or = try XCTUnwrap(conditions.first { $0["operator"] as? String == "OR" })
        XCTAssertEqual((or["conditions"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(SearchQuery.parse("OR invoice").text, ["invoice"], "a leading OR is ignored")
    }

    func testSizesAndNewOperators() {
        let q = SearchQuery.parse("larger:5M smaller:200k bcc:x@example.com is:answered has:noattachment")
        XCTAssertEqual(q.minSize, 5 * 1_048_576)
        XCTAssertEqual(q.maxSize, 200 * 1_024)
        XCTAssertEqual(q.bcc, ["x@example.com"])
        XCTAssertEqual(q.answered, true)
        XCTAssertEqual(q.hasAttachment, false)
        XCTAssertNil(SearchQuery.parseSize("lots"))
    }

    func testAnywhereIncludesTrashAndSpam() {
        let everywhere = SearchQuery.parse("invoice in:anywhere").filter(defaultMailboxId: nil, excludedMailboxIds: ["trash"], resolveMailbox: none)
        XCTAssertEqual(everywhere["text"] as? String, "invoice", "no mailbox restriction left")
        let normal = SearchQuery.parse("invoice").filter(defaultMailboxId: nil, excludedMailboxIds: ["trash"], resolveMailbox: none)
        XCTAssertNotNil(normal["conditions"])
    }

    func testScopeToCurrentMailbox() throws {
        let f = SearchQuery.parse("invoice").filter(defaultMailboxId: "inbox", excludedMailboxIds: ["trash"], resolveMailbox: none)
        let conditions = try XCTUnwrap(f["conditions"] as? [[String: Any]])
        XCTAssertTrue(conditions.contains { $0["inMailbox"] as? String == "inbox" })
        XCTAssertFalse(conditions.contains { $0["inMailboxOtherThan"] != nil })
    }

    func testTodayAndYesterday() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = Calendar.current.startOfDay(for: now)
        XCTAssertEqual(SearchQuery.parse("after:today", now: now).after, today)
        XCTAssertEqual(SearchQuery.parse("after:yesterday", now: now).after, Calendar.current.date(byAdding: .day, value: -1, to: today))
    }
}

final class SearchSnippetTests: XCTestCase {
    func testMarkedRunsAndEntities() {
        let h = HighlightedText(snippetHTML: "the <mark>budget</mark> &amp; plan for <mark>Q3</mark> &lt;draft&gt;")
        XCTAssertEqual(h.plain, "the budget & plan for Q3 <draft>")
        XCTAssertEqual(h.runs.filter(\.isMatch).map(\.text), ["budget", "Q3"])
        XCTAssertTrue(h.hasMatch)
    }

    func testOtherTagsAreDropped() {
        let h = HighlightedText(snippetHTML: "<b>bold</b> <a href=\"x\">link</a> <mark>hit</mark>")
        XCTAssertEqual(h.plain, "bold link hit")
        XCTAssertEqual(h.runs.filter(\.isMatch).map(\.text), ["hit"])
    }

    func testSnippetsAreRequestedForResults() async throws {
        var seen: [[Any]] = []
        let (client, _) = try await makeClient { calls in
            seen = calls
            return [["SearchSnippet/get", ["list": [["emailId": "M1", "subject": "Q3 <mark>budget</mark>", "preview": NSNull()]]] as [String: Any], "s"]]
        }
        let snippets = try await client.searchSnippets(filter: ["text": "budget"], emailIds: ["M1"])
        XCTAssertEqual(seen.first?[0] as? String, "SearchSnippet/get")
        XCTAssertEqual(snippets["M1"]?.subject?.plain, "Q3 budget")
        XCTAssertNil(snippets["M1"]?.preview)
    }
}

final class SearchSuggestionTests: XCTestCase {
    let people = [EmailAddress(name: "Imani Okafor", email: "imani@fernhill.example"),
                  EmailAddress(name: "Sam Whitlock", email: "sam@example.com")]
    let boxes = [SearchSuggester.MailboxRef(name: "Receipts", role: nil), SearchSuggester.MailboxRef(name: "Archive", role: "archive")]

    func testPersonSuggestionsForAPlainWord() {
        let s = SearchSuggester.suggestions(for: "ima", people: people, mailboxes: boxes, recents: [])
        XCTAssertEqual(s.prefix(3).map(\.replacement), ["from:imani@fernhill.example", "to:imani@fernhill.example", "with:imani@fernhill.example"])
        XCTAssertEqual(s.first?.title, "From: Imani Okafor")
    }

    func testOperatorCompletesValue() {
        let s = SearchSuggester.suggestions(for: "budget from:sa", people: people, mailboxes: boxes, recents: [])
        XCTAssertEqual(s.map(\.replacement), ["from:sam@example.com"])
        XCTAssertEqual(SearchSuggester.apply("from:sam@example.com", to: "budget from:sa"), "budget from:sam@example.com ")
        let folders = SearchSuggester.suggestions(for: "in:rec", people: people, mailboxes: boxes, recents: [])
        XCTAssertEqual(folders.map(\.replacement), ["in:Receipts"])
    }

    func testFiltersAndRecents() {
        XCTAssertTrue(SearchSuggester.suggestions(for: "attach", people: [], mailboxes: [], recents: []).contains { $0.replacement == "has:attachment" })
        let recents = SearchSuggester.suggestions(for: "", people: people, mailboxes: boxes, recents: ["from:sam invoice"])
        XCTAssertEqual(recents.map(\.fullQuery), ["from:sam invoice"])
        XCTAssertEqual(SearchSuggester.currentWord(#"subject:"q3 pl"#), #"subject:"q3 pl"#)
    }

    func testChipsDescribeAndRemoveTerms() {
        let text = #"from:sam subject:"q3 plan" -is:read OR newer_than:7d budget"#
        let chips = SearchQuery.chips(for: text)
        XCTAssertEqual(chips.map(\.label), ["From: sam", "Subject: q3 plan", "Not read", "Last 7 days", "Contains “budget”"])
        let removed = SearchQuery.removing(chips[3], from: text)
        XCTAssertEqual(removed, #"from:sam subject:"q3 plan" -is:read budget"#, "the dangling OR goes too")
    }
}
