import Foundation

/// Parses Fastmail/Gmail-style search syntax into a JMAP Email/query FilterCondition.
///
///     from:alice to:bob subject:"q3 plan" has:attachment is:unread is:flagged
///     in:archive after:2026-01-01 before:2026-02-01 older_than:30d newer_than:7d  free text
///     -word -from:news@example.com   from:a OR from:b   larger:5M   in:anywhere
///
/// Terms combine with AND. `OR` (in capitals) joins the terms either side of it. A leading
/// minus excludes. Free text matches sender, recipients, subject and body (Fastmail also
/// looks inside attachments).
public struct SearchQuery: Equatable {
    public var text: [String] = []
    public var from: [String] = []
    public var to: [String] = []
    public var cc: [String] = []
    public var bcc: [String] = []
    public var correspondents: [String] = []
    public var subject: [String] = []
    public var body: [String] = []
    public var hasAttachment: Bool?
    public var unread: Bool?
    public var flagged: Bool?
    public var answered: Bool?
    public var mailbox: String?
    public var after: Date?
    public var before: Date?
    public var minSize: Int?
    public var maxSize: Int?
    /// `in:anywhere` (or `in:all`, `in:*`): don't leave out Trash and Spam.
    public var includeTrashAndSpam = false
    /// Terms after a minus sign: messages matching any of them are left out.
    public var excluded: [SearchQuery] = []
    /// Terms joined by OR: each group needs at least one of its alternatives to match.
    public var anyOf: [[SearchQuery]] = []

    public init() {}

    public var isEmpty: Bool { self == SearchQuery() }

    public static func parse(_ input: String, now: Date = Date()) -> SearchQuery {
        // Group terms joined by OR; everything else is ANDed.
        var units: [[String]] = []
        var joinNext = false
        for token in tokenize(input) {
            if token == "OR" { joinNext = !units.isEmpty; continue }
            if joinNext { units[units.count - 1].append(token); joinNext = false } else { units.append([token]) }
        }
        var q = SearchQuery()
        for unit in units {
            if unit.count == 1 {
                q.apply(unit[0], now: now)
            } else {
                q.anyOf.append(unit.map { token in
                    var alternative = SearchQuery()
                    alternative.apply(token, now: now)
                    return alternative
                })
            }
        }
        return q
    }

    private mutating func apply(_ token: String, now: Date) {
        if token.count > 1, token.hasPrefix("-") {
            var negated = SearchQuery()
            negated.apply(String(token.dropFirst()), now: now)
            excluded.append(negated)
            return
        }
        guard let colon = token.firstIndex(of: ":"), colon != token.startIndex else {
            text.append(token); return
        }
        let key = token[..<colon].lowercased()
        let value = String(token[token.index(after: colon)...])
        guard !value.isEmpty else { text.append(token); return }
        let lower = value.lowercased()
        switch key {
        case "from": from.append(value)
        case "to": to.append(value)
        case "cc": cc.append(value)
        case "bcc": bcc.append(value)
        case "with", "anyone": correspondents.append(value)
        case "subject": subject.append(value)
        case "body": body.append(value)
        case "in", "folder", "mailbox":
            if ["anywhere", "all", "*"].contains(lower) { includeTrashAndSpam = true } else { mailbox = value }
        case "has" where ["attachment", "attachments", "file"].contains(lower):
            hasAttachment = true
        case "has" where ["noattachment", "no-attachment"].contains(lower):
            hasAttachment = false
        case "is":
            switch lower {
            case "unread": unread = true
            case "read", "seen": unread = false
            case "flagged", "starred", "pinned": flagged = true
            case "unflagged": flagged = false
            case "answered", "replied": answered = true
            default: text.append(token)
            }
        case "after", "since": after = Self.parseDay(value, now: now) ?? after
        case "before", "until": before = Self.parseDay(value, now: now, endOfDay: false) ?? before
        case "newer_than", "newer": after = Self.relative(value, now: now) ?? after
        case "older_than", "older": before = Self.relative(value, now: now) ?? before
        case "larger", "minsize": minSize = Self.parseSize(value) ?? minSize
        case "smaller", "maxsize": maxSize = Self.parseSize(value) ?? maxSize
        default: text.append(token)
        }
    }

    /// Builds the JMAP filter. `resolveMailbox` maps a name or role ("archive") to a mailbox id.
    /// `defaultMailboxId` limits the search to one mailbox (unless the query names one);
    /// otherwise `excludedMailboxIds` (Trash, Spam) are left out unless the query says `in:anywhere`.
    public func filter(defaultMailboxId: String?, excludedMailboxIds: [String] = [],
                       resolveMailbox: (String) -> String?) -> [String: Any] {
        var conditions = terms(resolveMailbox: resolveMailbox)
        if let name = mailbox, let id = resolveMailbox(name) {
            conditions.append(["inMailbox": id])
        } else if let defaultMailboxId {
            conditions.append(["inMailbox": defaultMailboxId])
        } else if !excludedMailboxIds.isEmpty, !includeTrashAndSpam {
            conditions.append(["inMailboxOtherThan": excludedMailboxIds])
        }
        return Self.combine(conditions, "AND")
    }

    /// Every condition except the search scope.
    func terms(resolveMailbox: (String) -> String?) -> [[String: Any]] {
        var conditions: [[String: Any]] = []
        func add(_ key: String, _ values: [String]) {
            for v in values { conditions.append([key: v]) }
        }
        add("text", text.isEmpty ? [] : [text.joined(separator: " ")])
        add("from", from)
        add("to", to)
        add("cc", cc)
        add("bcc", bcc)
        if !correspondents.isEmpty {
            let fields = correspondents.flatMap { address in
                ["from", "to", "cc", "bcc"].map { [$0: address] }
            }
            conditions.append(["operator": "OR", "conditions": fields])
        }
        add("subject", subject)
        add("body", body)
        if let hasAttachment { conditions.append(["hasAttachment": hasAttachment]) }
        if let unread { conditions.append([unread ? "notKeyword" : "hasKeyword": "$seen"]) }
        if let flagged { conditions.append([flagged ? "hasKeyword" : "notKeyword": "$flagged"]) }
        if let answered { conditions.append([answered ? "hasKeyword" : "notKeyword": "$answered"]) }
        if let after { conditions.append(["after": JMAPDate.string(after)]) }
        if let before { conditions.append(["before": JMAPDate.string(before)]) }
        if let minSize { conditions.append(["minSize": minSize]) }
        if let maxSize { conditions.append(["maxSize": maxSize]) }
        for group in anyOf {
            let alternatives = group.map { Self.combine($0.terms(resolveMailbox: resolveMailbox) + $0.mailboxTerm(resolveMailbox), "AND") }
                .filter { !$0.isEmpty }
            if !alternatives.isEmpty { conditions.append(Self.combine(alternatives, "OR")) }
        }
        for negated in excluded {
            let inner = negated.terms(resolveMailbox: resolveMailbox) + negated.mailboxTerm(resolveMailbox)
            if !inner.isEmpty { conditions.append(["operator": "NOT", "conditions": inner]) }
        }
        return conditions
    }

    private func mailboxTerm(_ resolve: (String) -> String?) -> [[String: Any]] {
        guard let name = mailbox, let id = resolve(name) else { return [] }
        return [["inMailbox": id]]
    }

    static func combine(_ conditions: [[String: Any]], _ op: String) -> [String: Any] {
        switch conditions.count {
        case 0: return [:]
        case 1 where op == "AND": return conditions[0]
        default: return ["operator": op, "conditions": conditions]
        }
    }

    // MARK: Helpers

    static func tokenize(_ s: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in s {
            if ch == "\"" { inQuotes.toggle(); continue }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        for format in ["yyyy-MM-dd", "yyyy/MM/dd", "MM/dd/yyyy"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    /// A date, or "today" / "yesterday". `before:today` means before the start of today.
    static func parseDay(_ s: String, now: Date, endOfDay: Bool = false) -> Date? {
        let calendar = Calendar.current
        switch s.lowercased() {
        case "today": return calendar.startOfDay(for: now)
        case "yesterday": return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        default: return parseDate(s) ?? relative(s, now: now)
        }
    }

    /// "500K", "5M", "2MB", "1G" or plain bytes.
    static func parseSize(_ s: String) -> Int? {
        var t = s.uppercased()
        if t.hasSuffix("B") && t.count > 1 { t.removeLast() }
        let multiplier: Double
        switch t.last {
        case "K": multiplier = 1_024; t.removeLast()
        case "M": multiplier = 1_048_576; t.removeLast()
        case "G": multiplier = 1_073_741_824; t.removeLast()
        default: multiplier = 1
        }
        guard let n = Double(t), n >= 0 else { return nil }
        return Int(n * multiplier)
    }

    static func relative(_ s: String, now: Date) -> Date? {
        guard let unit = s.last, let n = Int(s.dropLast()) else { return nil }
        let day: TimeInterval = 86_400
        switch unit {
        case "d": return now.addingTimeInterval(-Double(n) * day)
        case "w": return now.addingTimeInterval(-Double(n) * 7 * day)
        case "m": return Calendar.current.date(byAdding: .month, value: -n, to: now)
        case "y": return Calendar.current.date(byAdding: .year, value: -n, to: now)
        default: return nil
        }
    }
}
