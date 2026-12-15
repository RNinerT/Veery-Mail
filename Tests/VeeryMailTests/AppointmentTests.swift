import XCTest
@testable import VeeryMailCore

final class AppointmentDetectionTests: XCTestCase {
    var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()
    lazy var received = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 9))!
    let dentist = EmailAddress(name: "Bright Smiles Dental", email: "frontdesk@brightsmiles.example")

    func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testCalendarInvitationWins() throws {
        let ics = """
        BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:abc@example\r\nSUMMARY:Cleaning with Dr. Lee\r\n\
        DTSTART;TZID=America/New_York:20270106T143000\r\nDTEND;TZID=America/New_York:20270106T153000\r\n\
        LOCATION:12 Elm St\\, Springfield\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n
        """
        let a = try XCTUnwrap(AppointmentDetector.detect(subject: "Invitation", plainText: "Tuesday at 9 am appointment",
                                                         html: nil, sender: dentist, receivedAt: received, icsTexts: [ics],
                                                         now: received, calendar: calendar))
        XCTAssertEqual(a.source, .invitation)
        XCTAssertEqual(a.title, "Cleaning with Dr. Lee")
        XCTAssertEqual(a.start, date(2027, 1, 6, 14, 30))
        XCTAssertEqual(a.end, date(2027, 1, 6, 15, 30))
        XCTAssertEqual(a.location, "12 Elm St, Springfield")
    }

    func testCancelledInvitationIsIgnored() {
        let ics = "BEGIN:VCALENDAR\nMETHOD:CANCEL\nBEGIN:VEVENT\nUID:x\nSUMMARY:Gone\nDTSTART:20270106T143000Z\nEND:VEVENT\nEND:VCALENDAR"
        XCTAssertNil(AppointmentDetector.detect(subject: "Cancelled: Gone", plainText: "", html: nil, sender: nil,
                                                receivedAt: received, icsTexts: [ics], now: received, calendar: calendar))
    }

    func testSchemaOrgReservation() throws {
        let html = """
        <html><head><script type="application/ld+json">
        {"@context":"http://schema.org","@type":"FoodEstablishmentReservation","reservationNumber":"OT-7731",
         "startTime":"2026-12-19T19:30:00-05:00","partySize":"4",
         "reservationFor":{"@type":"FoodEstablishment","name":"Harbor Street Bistro",
           "address":{"@type":"PostalAddress","streetAddress":"88 Harbor St","addressLocality":"Portland","addressRegion":"ME"}}}
        </script></head><body>Thanks!</body></html>
        """
        let a = try XCTUnwrap(AppointmentDetector.detect(subject: "Your reservation", plainText: "", html: html, sender: nil,
                                                         receivedAt: received, now: received, calendar: calendar))
        XCTAssertEqual(a.source, .structuredData)
        XCTAssertEqual(a.title, "Harbor Street Bistro")
        XCTAssertEqual(a.start, date(2026, 12, 19, 19, 30))
        XCTAssertEqual(a.location, "Harbor Street Bistro, 88 Harbor St, Portland, ME")
        XCTAssertEqual(a.confirmationNumber, "OT-7731")
        XCTAssertFalse(a.allDay)
    }

    func testPlainTextConfirmation() throws {
        let text = """
        Hi Chris,

        Your appointment is confirmed.

        Order date: December 9, 2026
        Date and time: Wednesday, January 6, 2027 at 2:30 PM
        Location: 12 Elm Street, Springfield
        Confirmation number: BSD-48213

        Please cancel by January 4, 2027 to avoid a fee.
        """
        let a = try XCTUnwrap(AppointmentDetector.detect(subject: "Your appointment with Bright Smiles Dental is confirmed",
                                                         plainText: text, html: nil, sender: dentist,
                                                         receivedAt: received, now: received, calendar: calendar))
        XCTAssertEqual(a.source, .text)
        XCTAssertEqual(a.start, date(2027, 1, 6, 14, 30), "the appointment time, not the order date or the cancel-by date")
        XCTAssertFalse(a.allDay)
        XCTAssertEqual(a.title, "Appointment with Bright Smiles Dental")
        XCTAssertEqual(a.location, "12 Elm Street, Springfield")
        XCTAssertEqual(a.confirmationNumber, "BSD-48213")
        XCTAssertEqual(a.resolvedEnd(calendar: calendar), date(2027, 1, 6, 15, 30), "an hour when no end is given")
    }

    func testHTMLOnlyConfirmationKeepsLines() throws {
        let html = "<p>Booking confirmed!</p><table><tr><td>When:</td><td>Saturday, December 19, 2026 at 10:00 AM</td></tr>"
            + "<tr><td>Where: Riverside Physio, 4 Mill Lane</td></tr></table>"
        let a = try XCTUnwrap(AppointmentDetector.detect(subject: "Booking confirmed", plainText: "", html: html,
                                                         sender: EmailAddress(name: "Riverside Physio", email: "a@b.example"),
                                                         receivedAt: received, now: received, calendar: calendar))
        XCTAssertEqual(a.start, date(2026, 12, 19, 10))
        XCTAssertEqual(a.location, "Riverside Physio, 4 Mill Lane")
        XCTAssertEqual(a.title, "Appointment with Riverside Physio", "a generic subject falls back to the sender")
    }

    func testOrdinaryMailIsIgnored() {
        XCTAssertNil(AppointmentDetector.detect(subject: "Our winter sale ends December 31", plainText:
            "Shop now. Sale ends December 31, 2026 at 11:59 PM.", html: nil, sender: nil,
            receivedAt: received, now: received, calendar: calendar), "no confirmation wording")
        XCTAssertNil(AppointmentDetector.detect(subject: "Your appointment summary", plainText:
            "Thanks for visiting on Monday, November 2, 2026 at 3:00 PM.", html: nil, sender: nil,
            receivedAt: received, now: received, calendar: calendar), "a date in the past")
    }

    func testTitleCleanup() {
        XCTAssertEqual(AppointmentDetector.title(subject: "Re: Confirmed: Haircut at Studio 9", sender: nil), "Haircut at Studio 9")
        XCTAssertEqual(AppointmentDetector.title(subject: "Your consultation has been scheduled", sender: nil), "Consultation")
        XCTAssertEqual(AppointmentDetector.title(subject: "Booking confirmation", sender: nil), "Appointment")
    }
}
