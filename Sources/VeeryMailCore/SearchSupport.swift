import Foundation

// MARK: - Highlighted excerpts

/// A subject or body excerpt from the server with the matching words marked.
public struct HighlightedText: Equatable, Sendable {
    public struct Run: Equatable, Sendable {
        public let text: String
        public let isMatch: Bool
    }
    public let runs: [Run]

    public var plain: String { runs.map(\.text).joined() }
    public var hasMatch: Bool { runs.contains(where: \.isMatch) }

    /// Parses the server's HTML ("…the <mark>budget</mark> review…"). Only `<mark>` is
    /// interpreted; every other tag is dropped and entities are decoded, so nothing in a
    /// message can inject formatting or links.
    public init(snippetHTML: String) {
        var runs: [Run] = []
        var rest = Substring(snippetHTML)
        var inMark = false
        var buffer = ""
        func flush() {
            let decoded = Self.decodeEntities(buffer)
            if !decoded.isEmpty {
                if let last = runs.last, last.isMatch == inMark {
                    runs[runs.count - 1] = Run(text: last.text + decoded, isMatch: inMark)
                } else {
                    runs.append(Run(text: decoded, isMatch: inMark))
                }
            }
            buffer = ""
        }
        while let open = rest.firstIndex(of: "<") {
            buffer += rest[..<open]
            guard let close = rest[open...].firstIndex(of: ">") else { buffer += rest[open...]; rest = ""; break }
            let tag = rest[rest.index(after: open)..<close].lowercased().trimmingCharacters(in: .whitespaces)
            if tag == "mark" { flush(); inMark = true } else if tag == "/mark" { flush(); inMark = false }
            rest = rest[rest.index(after: close)...]
        }
        buffer += rest
        flush()
        self.runs = runs
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " ")] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }
}

public struct SearchSnippet: Equatable, Sendable {
    public let emailId: String
    public let subject: HighlightedText?
    public let preview: HighlightedText?

    public init(emailId: String, subject: HighlightedText?, preview: HighlightedText?) {
        self.emailId = emailId; self.subject = subject; self.preview = preview
    }
}

extension JMAPClient {
    /// Highlighted subject and body excerpts for search results (RFC 8621 SearchSnippet/get).
    /// The server finds the excerpt anywhere in the message, not just its first lines.
    public func searchSnippets(filter: [String: Any], emailIds: [String]) async throws -> [String: SearchSnippet] {
        guard !emailIds.isEmpty, let account = session?.mailAccountId else { return [:] }
        let r = try await call([Invocation("SearchSnippet/get",
                                           ["accountId": account, "filter": filter, "emailIds": emailIds], id: "s")])
        let list = r.first { $0.name == "SearchSnippet/get" }?.args["list"] as? [[String: Any]] ?? []
        var out: [String: SearchSnippet] = [:]
        for item in list {
            guard let id = item["emailId"] as? String else { continue }
            out[id] = SearchSnippet(emailId: id,
                                    subject: (item["subject"] as? String).map(HighlightedText.init(snippetHTML:)),
                                    preview: (item["preview"] as? String).map(HighlightedText.init(snippetHTML:)))
        }
        return out
    }
}

// MARK: - Suggestions

/// One suggestion under the search field. Choosing it replaces the word being typed with
/// `replacement` (a search term such as `from:ann@example.com`), or runs `fullQuery`.
public struct SearchSuggestion: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case recent, person, mailbox, filter, date, text }
    public let kind: Kind
    public let title: String
    public let detail: String?
    public let symbol: String
    /// The term to insert in place of the word being typed (nil for a recent search).
    public let replacement: String?
    /// A complete query to run (recent searches).
    public let fullQuery: String?
    public var id: String { kind.rawValue + "|" + (replacement ?? fullQuery ?? title) }
}

public enum SearchSuggester {
    public struct MailboxRef: Sendable { public let name: String; public let role: String?
        public init(name: String, role: String?) { self.name = name; self.role = role } }

    /// The word currently being typed (after the last space outside quotes).
    public static func currentWord(_ text: String) -> String {
        var inQuotes = false
        var start = text.startIndex
        for i in text.indices {
            if text[i] == "\"" { inQuotes.toggle() }
            if text[i].isWhitespace && !inQuotes { start = text.index(after: i) }
        }
        return String(text[start...])
    }

    /// Replaces the word being typed with `term` and adds a trailing space.
    public static func apply(_ term: String, to text: String) -> String {
        let word = currentWord(text)
        let base = String(text.dropLast(word.count))
        return base + term + " "
    }

    public static func suggestions(for text: String, people: [EmailAddress], mailboxes: [MailboxRef],
                                   recents: [String], limit: Int = 8) -> [SearchSuggestion] {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return recents.prefix(6).map {
                SearchSuggestion(kind: .recent, title: $0, detail: nil, symbol: "clock.arrow.circlepath",
                                 replacement: nil, fullQuery: $0)
            }
        }
        let word = currentWord(text)
        var out: [SearchSuggestion] = []

        // An operator being typed ("from:an") completes against people or mailboxes.
        let lowerWord = word.lowercased()
        let typedKey = lowerWord.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let typedValue = lowerWord.contains(":") ? String(lowerWord.split(separator: ":", maxSplits: 1).dropFirst().first ?? "") : lowerWord
        let personKeys = ["from", "to", "cc", "bcc", "with"]
        if lowerWord.contains(":") {
            if personKeys.contains(typedKey) {
                for p in matchingPeople(typedValue, people).prefix(5) {
                    out.append(person(p, key: typedKey))
                }
            } else if ["in", "folder", "mailbox"].contains(typedKey) {
                for m in matchingMailboxes(typedValue, mailboxes).prefix(5) { out.append(mailbox(m)) }
            }
            return Array(out.prefix(limit))
        }

        guard word.count >= 2 else { return filters(matching: lowerWord, limit: limit) }
        // A plain word: people first (as From / To / Anyone), then folders and filters.
        let matches = matchingPeople(lowerWord, people)
        if let first = matches.first {
            out.append(person(first, key: "from"))
            out.append(person(first, key: "to"))
            out.append(person(first, key: "with"))
        }
        for p in matches.dropFirst().prefix(2) { out.append(person(p, key: "from")) }
        for m in matchingMailboxes(lowerWord, mailboxes).prefix(2) { out.append(mailbox(m)) }
        out += filters(matching: lowerWord, limit: 3)
        return Array(out.prefix(limit))
    }

    static func matchingPeople(_ q: String, _ people: [EmailAddress]) -> [EmailAddress] {
        guard !q.isEmpty else { return [] }
        return people.filter { p in
            p.email.lowercased().hasPrefix(q) || p.email.lowercased().contains("." + q) ||
            (p.name ?? "").lowercased().split(separator: " ").contains { $0.hasPrefix(q) } ||
            (p.name ?? "").lowercased().hasPrefix(q)
        }
    }

    static func matchingMailboxes(_ q: String, _ boxes: [MailboxRef]) -> [MailboxRef] {
        boxes.filter { q.isEmpty || $0.name.lowercased().hasPrefix(q) || $0.name.lowercased().contains(" " + q) }
    }

    static func person(_ p: EmailAddress, key: String) -> SearchSuggestion {
        let label: String
        switch key {
        case "to": label = "To"
        case "cc": label = "Cc"
        case "bcc": label = "Bcc"
        case "with": label = "From or to"
        default: label = "From"
        }
        // Relay-rewritten names ("Jane - jane at example.com") are shown cleaned up, as in the list.
        let name = p.name?.isEmpty == false ? p.cleaned.name : p.email
        return SearchSuggestion(kind: .person, title: "\(label): \(name)", detail: p.name == nil ? nil : p.email,
                                symbol: key == "to" ? "paperplane" : (key == "with" ? "arrow.left.arrow.right" : "person"),
                                replacement: "\(key):\(p.email)", fullQuery: nil)
    }

    static func mailbox(_ m: MailboxRef) -> SearchSuggestion {
        let value = m.name.contains(" ") ? "\"\(m.name)\"" : m.name
        return SearchSuggestion(kind: .mailbox, title: "In: \(m.name)", detail: nil, symbol: "folder",
                                replacement: "in:\(m.role ?? value)", fullQuery: nil)
    }

    /// Filters offered when a typed word matches their name, or for a one-letter start.
    static let filterCatalog: [(keywords: [String], title: String, symbol: String, term: String, kind: SearchSuggestion.Kind)] = [
        (["has", "attachment", "file", "pdf"], "Has attachment", "paperclip", "has:attachment", .filter),
        (["unread", "is", "new"], "Unread", "envelope.badge", "is:unread", .filter),
        (["flagged", "is", "starred"], "Flagged", "flag", "is:flagged", .filter),
        (["answered", "replied", "is"], "Replied to", "arrowshape.turn.up.left", "is:answered", .filter),
        (["today", "date", "day"], "Today", "calendar", "after:today", .date),
        (["yesterday", "date"], "Since yesterday", "calendar", "after:yesterday", .date),
        (["week", "last", "date", "7"], "Last 7 days", "calendar", "newer_than:7d", .date),
        (["month", "last", "date", "30"], "Last 30 days", "calendar", "newer_than:30d", .date),
        (["year", "last", "date"], "Last 12 months", "calendar", "newer_than:1y", .date),
        (["older", "old", "date"], "Older than a year", "calendar", "older_than:1y", .date),
        (["large", "big", "size", "larger"], "Larger than 5 MB", "externaldrive", "larger:5M", .filter),
        (["anywhere", "trash", "spam", "everywhere", "all"], "Include Trash and Spam", "tray.full", "in:anywhere", .filter),
    ]

    static func filters(matching word: String, limit: Int) -> [SearchSuggestion] {
        guard !word.isEmpty else { return [] }
        return filterCatalog.filter { entry in entry.keywords.contains { $0.hasPrefix(word) } || entry.title.lowercased().hasPrefix(word) }
            .prefix(limit)
            .map { SearchSuggestion(kind: $0.kind, title: $0.title, detail: $0.term, symbol: $0.symbol,
                                    replacement: $0.term, fullQuery: nil) }
    }
}

// MARK: - Describing a query

/// A removable chip for each part of a query, shown above search results.
public struct SearchChip: Equatable, Sendable, Identifiable {
    public let id: Int
    public let label: String
    /// The original term in the query text, removed when the chip is closed.
    public let term: String
}

extension SearchQuery {
    /// The terms of `text` as chips, in order. Free words are grouped into one "Contains" chip.
    public static func chips(for input: String, mailboxName: (String) -> String? = { _ in nil }) -> [SearchChip] {
        let tokens = tokenizeKeepingQuotes(input)
        var chips: [SearchChip] = []
        for (i, raw) in tokens.enumerated() where raw != "OR" {
            let token = raw.replacingOccurrences(of: "\"", with: "")
            let negated = token.count > 1 && token.hasPrefix("-")
            let body = negated ? String(token.dropFirst()) : token
            var label = describe(body, mailboxName: mailboxName)
            if negated { label = "Not " + label.prefix(1).lowercased() + label.dropFirst() }
            chips.append(SearchChip(id: i, label: label, term: raw))
        }
        return chips
    }

    /// Removes one term (as returned in a chip) from the query text.
    public static func removing(_ chip: SearchChip, from input: String) -> String {
        var tokens = tokenizeKeepingQuotes(input)
        guard chip.id < tokens.count else { return input }
        tokens.remove(at: chip.id)
        // The OR that joined this term to a neighbour goes with it.
        if chip.id > 0, tokens[chip.id - 1] == "OR" { tokens.remove(at: chip.id - 1) }
        else if chip.id < tokens.count, tokens[chip.id] == "OR" { tokens.remove(at: chip.id) }
        // Drop an OR left dangling at either end or doubled.
        var cleaned: [String] = []
        for t in tokens {
            if t == "OR", cleaned.isEmpty || cleaned.last == "OR" { continue }
            cleaned.append(t)
        }
        while cleaned.last == "OR" { cleaned.removeLast() }
        return cleaned.joined(separator: " ")
    }

    static func describe(_ token: String, mailboxName: (String) -> String?) -> String {
        guard let colon = token.firstIndex(of: ":"), colon != token.startIndex else { return "Contains “\(token)”" }
        let key = token[..<colon].lowercased()
        let value = String(token[token.index(after: colon)...])
        switch key {
        case "from": return "From: \(value)"
        case "to": return "To: \(value)"
        case "cc": return "Cc: \(value)"
        case "bcc": return "Bcc: \(value)"
        case "with", "anyone": return "From or to: \(value)"
        case "subject": return "Subject: \(value)"
        case "body": return "Body: \(value)"
        case "in", "folder", "mailbox":
            return ["anywhere", "all", "*"].contains(value.lowercased()) ? "Including Trash and Spam" : "In: \(mailboxName(value) ?? value)"
        case "has": return value.lowercased().hasPrefix("no") ? "No attachment" : "Has attachment"
        case "is":
            switch value.lowercased() {
            case "unread": return "Unread"
            case "read", "seen": return "Read"
            case "flagged", "starred", "pinned": return "Flagged"
            case "unflagged": return "Not flagged"
            case "answered", "replied": return "Replied to"
            default: return token
            }
        case "after", "since": return "After \(value)"
        case "before", "until": return "Before \(value)"
        case "newer_than", "newer": return "Last \(friendlyAge(value))"
        case "older_than", "older": return "Older than \(friendlyAge(value))"
        case "larger", "minsize": return "Larger than \(value)"
        case "smaller", "maxsize": return "Smaller than \(value)"
        default: return "Contains “\(token)”"
        }
    }

    static func friendlyAge(_ v: String) -> String {
        guard let unit = v.last, let n = Int(v.dropLast()) else { return v }
        let name: String
        switch unit {
        case "d": name = n == 1 ? "day" : "days"
        case "w": name = n == 1 ? "week" : "weeks"
        case "m": name = n == 1 ? "month" : "months"
        case "y": name = n == 1 ? "year" : "years"
        default: return v
        }
        return n == 1 ? name : "\(n) \(name)"
    }

    /// Like `tokenize` but keeps the quotes, so terms can be removed and the text rebuilt.
    static func tokenizeKeepingQuotes(_ s: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in s {
            if ch == "\"" { inQuotes.toggle() }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}
