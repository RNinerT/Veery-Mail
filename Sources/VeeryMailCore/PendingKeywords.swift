import Foundation

/// Read/unread (or flag) changes made in the app that the server hasn't confirmed yet.
///
/// A list refresh that was already in flight when you opened a message answers with the old
/// state. Without this, that late answer paints the message unread again. Each change is
/// applied over server data until it is confirmed, and also over any answer to a request that
/// started before it was confirmed, because that answer can't include it.
public struct PendingKeywords: Sendable {
    struct Change: Sendable {
        let keyword: String
        let on: Bool
        var confirmedAt: Date?
    }

    /// By thread id.
    private var changes: [String: Change] = [:]

    public init() {}

    public var isEmpty: Bool { changes.isEmpty }

    public mutating func begin(_ keyword: String, on: Bool, threads: Set<String>) {
        for t in threads { changes[t] = Change(keyword: keyword, on: on, confirmedAt: nil) }
    }

    public mutating func confirm(threads: Set<String>, at date: Date) {
        for t in threads { changes[t]?.confirmedAt = date }
    }

    /// The change didn't happen: stop applying it.
    public mutating func cancel(threads: Set<String>) {
        for t in threads { changes[t] = nil }
    }

    /// Forgets changes confirmed long enough ago that no older request can still be answering.
    public mutating func prune(now: Date, after seconds: TimeInterval = 120) {
        changes = changes.filter { _, c in c.confirmedAt.map { now.timeIntervalSince($0) < seconds } ?? true }
    }

    /// Server rows from a request issued at `issuedAt`, with pending changes applied.
    public func apply(to rows: [EmailSummary], issuedAt: Date) -> [EmailSummary] {
        guard !changes.isEmpty else { return rows }
        return rows.map { row in
            guard let c = changes[row.threadId], c.confirmedAt.map({ issuedAt < $0 }) ?? true else { return row }
            var r = row
            r.keywords[c.keyword] = c.on ? true : nil
            return r
        }
    }

    public func apply(to emails: [EmailDetail], issuedAt: Date) -> [EmailDetail] {
        guard !changes.isEmpty else { return emails }
        return emails.map { email in
            guard let c = changes[email.threadId], c.confirmedAt.map({ issuedAt < $0 }) ?? true else { return email }
            var e = email
            e.keywords[c.keyword] = c.on ? true : nil
            return e
        }
    }
}
