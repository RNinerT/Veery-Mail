import Foundation

/// An appointment found in an email, ready to become a calendar event.
public struct DetectedAppointment: Equatable, Sendable {
    public enum Source: String, Sendable {
        /// An attached calendar invitation (.ics).
        case invitation
        /// schema.org booking data in the HTML (the markup behind Gmail's reservation cards).
        case structuredData
        /// Dates and times found in the text of a confirmation email.
        case text
    }

    public var title: String
    public var start: Date
    public var end: Date?
    public var allDay: Bool
    public var location: String?
    public var notes: String?
    public var confirmationNumber: String?
    public let source: Source

    /// The end to use: as given, else an hour for a timed appointment or the whole day.
    public func resolvedEnd(calendar: Calendar = .current) -> Date {
        if let end, end > start { return end }
        return allDay ? (calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start)) ?? start)
                      : start.addingTimeInterval(3600)
    }
}

/// Finds appointment details in confirmation emails. Runs entirely on the Mac: nothing is sent anywhere.
public enum AppointmentDetector {
    public static func detect(_ email: EmailDetail, icsTexts: [String] = [], now: Date = Date(),
                              calendar: Calendar = .current) -> DetectedAppointment? {
        detect(subject: email.subject ?? "", plainText: email.plainText, html: email.html,
               sender: email.from?.first, receivedAt: email.receivedAt, icsTexts: icsTexts,
               now: now, calendar: calendar)
    }

    public static func detect(subject: String, plainText: String, html: String?, sender: EmailAddress?,
                              receivedAt: Date, icsTexts: [String] = [], now: Date = Date(),
                              calendar: Calendar = .current) -> DetectedAppointment? {
        // Too old to be useful: an appointment that already happened.
        let earliest = min(receivedAt, now).addingTimeInterval(-6 * 3600)
        if let found = fromInvitations(icsTexts, earliest: earliest, calendar: calendar) { return found }
        if let html, let found = fromStructuredData(html, earliest: earliest, calendar: calendar) { return found }
        let text = plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? html.map(textFromHTML) ?? "" : plainText
        return fromText(subject: subject, text: text, sender: sender, receivedAt: receivedAt,
                        earliest: earliest, calendar: calendar)
    }

    // MARK: Calendar invitations

    static func fromInvitations(_ texts: [String], earliest: Date, calendar: Calendar) -> DetectedAppointment? {
        for ics in texts {
            if ics.uppercased().contains("METHOD:CANCEL") { continue }
            guard let event = CalendarICS.events(ics, calendar: calendar)
                .filter({ $0.end > earliest }).min(by: { $0.start < $1.start }) else { continue }
            return DetectedAppointment(title: event.title, start: event.start, end: event.end, allDay: event.allDay,
                                       location: nonEmpty(event.location), notes: nonEmpty(event.notes),
                                       confirmationNumber: nil, source: .invitation)
        }
        return nil
    }

    // MARK: schema.org JSON-LD

    static let reservationTypes: Set<String> = [
        "Event", "EventReservation", "Reservation", "FoodEstablishmentReservation", "LodgingReservation",
        "FlightReservation", "TrainReservation", "BusReservation", "RentalCarReservation", "TaxiReservation",
        "ServiceReservation", "BoatReservation", "TicketReservation",
    ]

    static func fromStructuredData(_ html: String, earliest: Date, calendar: Calendar) -> DetectedAppointment? {
        let pattern = #"<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let ns = html as NSString
        var items: [[String: Any]] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let body = ns.substring(with: match.range(at: 1))
            guard let data = body.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            collect(json, into: &items)
        }
        let found = items.compactMap { appointment(fromSchema: $0, calendar: calendar) }.filter { $0.resolvedEnd(calendar: calendar) > earliest }
        return found.min { $0.start < $1.start }
    }

    private static func collect(_ json: Any, into items: inout [[String: Any]]) {
        if let array = json as? [Any] { array.forEach { collect($0, into: &items) }; return }
        guard let object = json as? [String: Any] else { return }
        if let graph = object["@graph"] { collect(graph, into: &items) }
        if types(object).contains(where: reservationTypes.contains) { items.append(object) }
    }

    private static func types(_ object: [String: Any]) -> [String] {
        if let t = object["@type"] as? String { return [t] }
        return object["@type"] as? [String] ?? []
    }

    static func appointment(fromSchema item: [String: Any], calendar: Calendar) -> DetectedAppointment? {
        let target = item["reservationFor"] as? [String: Any] ?? [:]
        let startKeys = ["startTime", "startDate", "checkinTime", "checkinDate", "departureTime", "pickupTime", "doorTime"]
        let endKeys = ["endTime", "endDate", "checkoutTime", "checkoutDate", "arrivalTime", "dropoffTime"]
        func first(_ keys: [String], in objects: [[String: Any]]) -> String? {
            for object in objects { for key in keys { if let v = object[key] as? String, !v.isEmpty { return v } } }
            return nil
        }
        guard let startText = first(startKeys, in: [item, target]),
              let (start, dateOnly) = parseSchemaDate(startText, calendar: calendar) else { return nil }
        let end = first(endKeys, in: [item, target]).flatMap { parseSchemaDate($0, calendar: calendar)?.0 }

        var title = (target["name"] as? String) ?? (item["name"] as? String) ?? ""
        if types(item).contains("FlightReservation") {
            let airline = (target["airline"] as? [String: Any])?["iataCode"] as? String ?? ""
            let number = target["flightNumber"] as? String ?? ""
            let to = ((target["arrivalAirport"] as? [String: Any])?["iataCode"] as? String)
            title = "Flight \(airline)\(number)" + (to.map { " to \($0)" } ?? "")
        }
        if title.isEmpty, let provider = (item["provider"] as? [String: Any])?["name"] as? String { title = provider }
        if title.isEmpty { title = "Reservation" }

        var placeSource: Any? = target["location"] ?? target["departureAirport"]
        if placeSource == nil, target["address"] != nil { placeSource = target }
        if placeSource == nil { placeSource = item["location"] }
        let location = describePlace(placeSource)
        let number = (item["reservationNumber"] as? String) ?? (item["confirmationNumber"] as? String)
        return DetectedAppointment(title: title, start: start, end: end, allDay: dateOnly,
                                   location: location, notes: nil, confirmationNumber: nonEmpty(number),
                                   source: .structuredData)
    }

    static func describePlace(_ value: Any?) -> String? {
        if let s = value as? String { return nonEmpty(s) }
        guard let place = value as? [String: Any] else { return nil }
        var parts: [String] = []
        if let name = place["name"] as? String { parts.append(name) }
        if let address = place["address"] as? String {
            parts.append(address)
        } else if let a = place["address"] as? [String: Any] {
            let line = [a["streetAddress"], a["addressLocality"], a["addressRegion"], a["postalCode"]]
                .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
            if !line.isEmpty { parts.append(line) }
        }
        return nonEmpty(parts.joined(separator: ", "))
    }

    /// ISO 8601 with or without time zone, or a plain date (all day).
    static func parseSchemaDate(_ s: String, calendar: Calendar) -> (Date, Bool)? {
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            iso.formatOptions = options
            if let d = iso.date(from: s) { return (d, false) }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return (d, false) }
        }
        f.dateFormat = "yyyy-MM-dd"
        if let d = f.date(from: s) { return (d, true) }
        return nil
    }

    // MARK: Text

    static let confirmationWords = ["appointment", "reservation", "booking", "booked", "confirmed", "confirmation",
                                    "scheduled", "reminder", "your visit", "check-in", "check in", "see you",
                                    "is set for", "table for", "rescheduled", "consultation", "session"]
    /// Words near a date that point at the appointment itself.
    static let anchorWords = ["appointment", "reservation", "booking", "scheduled", "date", "time", "when", "arrive",
                              "arrival", "check-in", "check in", "starts", "start time", "visit", "see you", "at your",
                              "is set for", "is on", "is at"]
    /// Words near a date that mean it isn't the appointment.
    static let ignoreWords = ["order date", "ordered", "sent", "received", "posted", "expires", "expiration", "expiry",
                              "cancel by", "cancellation", "cancel before", "deadline", "valid until", "valid through",
                              "copyright", "©", "unsubscribe", "invoice date", "payment due", "billed", "member since",
                              "last updated", "privacy", "free cancellation until"]

    static func fromText(subject: String, text: String, sender: EmailAddress?, receivedAt: Date,
                         earliest: Date, calendar: Calendar) -> DetectedAppointment? {
        let body = String(text.prefix(12_000))
        let lowerSubject = subject.lowercased()
        let opening = String(body.prefix(3_000)).lowercased()
        guard confirmationWords.contains(where: { lowerSubject.contains($0) || opening.contains($0) }) else { return nil }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }

        struct Candidate { let date: Date; let duration: TimeInterval; let hasTime: Bool; let score: Int; let position: Int }
        var candidates: [Candidate] = []
        let latest = receivedAt.addingTimeInterval(2 * 366 * 86_400)
        for (inSubject, source) in [(true, subject), (false, body)] {
            let ns = source as NSString
            for match in detector.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                guard let raw = match.date else { continue }
                let date = inZone(raw, calendar: calendar)
                guard date > earliest, date < latest else { continue }
                let matched = ns.substring(with: match.range)
                let line = ns.substring(with: ns.lineRange(for: match.range)).lowercased()
                let hasTime = timePattern.firstMatch(in: matched, range: NSRange(location: 0, length: (matched as NSString).length)) != nil
                var score = 0
                if hasTime { score += 4 }
                if anchorWords.contains(where: line.contains) { score += 3 }
                if inSubject { score += 2 }
                if ignoreWords.contains(where: line.contains) { score -= 6 }
                candidates.append(Candidate(date: date, duration: match.duration, hasTime: hasTime, score: score,
                                            position: inSubject ? -1 : match.range.location))
            }
        }
        guard let best = candidates.max(by: { ($0.score, -$0.position) < ($1.score, -$1.position) }),
              best.score >= 4 else { return nil }

        // The text detector reads times in the system time zone; use the caller's calendar instead.
        let when = best.date
        let start = best.hasTime ? when : calendar.startOfDay(for: when)
        let end = best.duration > 0 ? when.addingTimeInterval(best.duration) : nil
        let number = confirmationNumber(in: body)
        var notes = "From \(sender.map { $0.cleaned.name } ?? "email"): \(subject)"
        if let number { notes += "\nConfirmation: \(number)" }
        return DetectedAppointment(title: title(subject: subject, sender: sender), start: start, end: end,
                                   allDay: !best.hasTime, location: location(in: body), notes: notes,
                                   confirmationNumber: number, source: .text)
    }

    /// The same wall-clock time, moved from the system time zone into `calendar`'s.
    static func inZone(_ date: Date, calendar: Calendar) -> Date {
        guard calendar.timeZone != TimeZone.current else { return date }
        var system = Calendar(identifier: .gregorian)
        system.timeZone = .current
        let parts = system.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return calendar.date(from: parts) ?? date
    }

    static let timePattern = try! NSRegularExpression(
        pattern: #"\b\d{1,2}(:\d{2})?\s*([ap]\.?\s?m\.?)|\b\d{1,2}:\d{2}\b|\bnoon\b"#, options: [.caseInsensitive])

    static func location(in text: String) -> String? {
        let labels = #"^\s*(location|address|where|venue|place|clinic|office|meeting point|store)\s*[:：]\s*(.+)$"#
        if let regex = try? NSRegularExpression(pattern: labels, options: [.caseInsensitive, .anchorsMatchLines]) {
            let ns = text as NSString
            if let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                let value = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return String(value.prefix(200)) }
            }
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue),
           let m = detector.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let value = (text as NSString).substring(with: m.range)
                .replacingOccurrences(of: "\n", with: ", ").trimmingCharacters(in: .whitespaces)
            return nonEmpty(String(value.prefix(200)))
        }
        return nil
    }

    static func confirmationNumber(in text: String) -> String? {
        let pattern = #"(?:confirmation|booking|reservation|reference|appointment)\s*(?:number|no\.?|#|code|id)\s*[:#]?\s*([A-Z0-9][A-Z0-9-]{3,})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let value = ns.substring(with: m.range(at: 1))
        return value.rangeOfCharacter(from: .decimalDigits) == nil ? nil : value
    }

    /// "Re: Confirmed: Your appointment with Dr. Lee is confirmed" → "Appointment with Dr. Lee".
    static func title(subject: String, sender: EmailAddress?) -> String {
        var t = subject.trimmingCharacters(in: .whitespaces)
        let patterns = [#"^((re|fwd?|fw)\s*:\s*)+"#,
                        #"^(appointment\s+)?(confirmation|confirmed|reminder|booking confirmation|reservation confirmation)\s*[:\-–—|]\s*"#,
                        #"\s*(is|has been|was)\s+(confirmed|scheduled|booked|set)[.!]*$"#,
                        #"\s*[-–—|]\s*(confirmation|confirmed|reminder)[.!]*$"#,
                        #"\s+(confirmed|confirmation)[.!]*$"#,
                        #"^(your|you have an?|you're booked for an?)\s+"#]
        for p in patterns {
            t = t.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = ["", "appointment", "booking", "reservation", "confirmation", "appointment confirmation",
                       "booking confirmation", "reservation confirmation", "appointment reminder"]
        if generic.contains(t.lowercased()) {
            let who = sender?.cleaned.name ?? ""
            return who.isEmpty ? "Appointment" : "Appointment with \(who)"
        }
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    /// HTML to text with line breaks kept, for label-based extraction. Tags and entities only.
    static func textFromHTML(_ html: String) -> String {
        var s = html.replacingOccurrences(of: #"(?is)<(script|style|head)[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|tr|li|h[1-6]|table)>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        s = s.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        return s.replacingOccurrences(of: #"\n\s*\n+"#, with: "\n", options: .regularExpression)
    }

    static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
