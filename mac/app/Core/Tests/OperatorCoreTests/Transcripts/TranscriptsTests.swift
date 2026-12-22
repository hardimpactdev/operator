import Foundation
import Testing
@testable import OperatorCore

@Suite("transcripts")
struct TranscriptsTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
        return calendar
    }
    private let locale = Locale(identifier: "en_US")
    /// Tuesday 13 October 2026, 15:00 in Amsterdam.
    private let now = Transcripts.date("2026-10-13T13:00:00Z")!

    @Test("stored runs need an id and text; blank runs are never kept")
    func savedRuns() {
        let stored = StoredJSON.parse(#"[{"id":"a","text":"hello"},{"id":"b","text":"  \n"},{"id":3,"text":"x"},{"text":"x"},null,"x",{"id":"c","text":"world"}]"#)
        #expect(Transcripts.runs(from: stored).map(\.id) == ["a", "c"])
        #expect(Transcripts.runs(from: .object([:])) == [])
        #expect(Transcripts.kept([Run(id: "a", text: " "), Run(id: "b", text: "b")]).map(\.id) == ["b"])
    }

    @Test("at most 100 runs; a new run goes first and replaces its id")
    func limit() {
        let runs = (0..<120).map { Run(id: "\($0)", text: "run \($0)") }
        #expect(Transcripts.kept(runs).count == 100)
        let stored = StoredJSON.array(runs.map(\.stored))
        #expect(Transcripts.runs(from: stored).count == 100)
        let updated = Transcripts.adding(Run(id: "5", text: "again", delivery: .notPasted), to: Array(runs.prefix(10)))
        #expect(updated.map(\.id) == ["5", "0", "1", "2", "3", "4", "6", "7", "8", "9"])
        #expect(updated[0].delivery == .notPasted)
    }

    @Test("unknown and older fields survive, also of an unexpected type")
    func unknownFields() throws {
        let json = #"{"id":"a","text":"hi","seconds":0.25,"duration":"old","audioPath":"/tmp/x.wav","delivery":"not_pasted","mode":"other","cleanup":{"model":"qwen35-4b","original":"hi um"},"created":"2026-10-13T08:00:00.000Z"}"#
        let run = try #require(Run(stored: StoredJSON.parse(json)!))
        #expect(run.seconds == 0.25)
        #expect(run.duration == nil)
        #expect(run.mode == nil)
        #expect(run.delivery == .notPasted)
        #expect(run.cleanup?["original"] == .string("hi um"))
        #expect(run.stored == StoredJSON.parse(json))
        let again = try JSONDecoder().decode(Run.self, from: JSONEncoder().encode(run))
        #expect(again == run)
    }

    @Test("day labels: Today, Yesterday, the weekday, then the date")
    func dayLabels() {
        func label(_ iso: String?) -> String { Transcripts.dayLabel(iso, now: now, calendar: calendar, locale: locale) }
        #expect(label("2026-10-13T06:00:00Z") == "Today")
        #expect(label("2026-10-12T10:00:00Z") == "Yesterday")
        #expect(label("2026-10-09T10:00:00Z") == "Friday")
        #expect(label("2026-10-06T10:00:00Z") == "October 6")
        #expect(label("2025-12-24T10:00:00Z") == "December 24, 2025")
        #expect(label("not a date") == "Earlier")
        #expect(label(nil) == "Earlier")
    }

    @Test("days follow the local calendar, not UTC")
    func localDays() {
        // 22:30 UTC on the 12th is 00:30 on the 13th in Amsterdam.
        #expect(Transcripts.dayLabel("2026-10-12T22:30:00Z", now: now, calendar: calendar, locale: locale) == "Today")
        #expect(Transcripts.dayLabel("2026-10-12T21:30:00Z", now: now, calendar: calendar, locale: locale) == "Yesterday")
    }

    @Test("consecutive runs share a day header")
    func byDay() {
        let runs = [
            Run(id: "1", text: "a", created: "2026-10-13T10:00:00Z"),
            Run(id: "2", text: "b", created: "2026-10-13T08:00:00Z"),
            Run(id: "3", text: "c", created: "2026-10-12T08:00:00Z"),
            Run(id: "4", text: "d", created: "nope"),
        ]
        let days = Transcripts.byDay(runs, now: now, calendar: calendar, locale: locale)
        #expect(days.map(\.label) == ["Today", "Yesterday", "Earlier"])
        #expect(days.map { $0.runs.map(\.id) } == [["1", "2"], ["3"], ["4"]])
    }

    @Test("the clock shows the local time")
    func clock() {
        // macOS puts a narrow no-break space before AM/PM.
        #expect(Transcripts.clock("2026-10-13T08:05:00Z", calendar: calendar, locale: locale).replacingOccurrences(of: "\u{202F}", with: " ") == "10:05 AM")
        #expect(Transcripts.clock("x", calendar: calendar, locale: locale) == "")
    }

    @Test("flyout timestamps use today, yesterday, then an ISO date")
    func panelTimestamps() {
        func label(_ iso: String?) -> String {
            Transcripts.panelTimestamp(iso, now: now, calendar: calendar, locale: Locale(identifier: "nl_NL"))
        }
        #expect(label("2026-10-13T10:49:00Z") == "12:49")
        #expect(label("2026-10-12T10:49:00Z") == "12:49 - Yesterday")
        #expect(label("2026-04-03T10:49:00.123Z") == "12:49 - 2026-04-03")
        #expect(label("2025-12-31T11:49:00Z") == "12:49 - 2025-12-31")
        #expect(label("2026-10-14T10:49:00Z") == "12:49 - 2026-10-14")
        #expect(label(nil) == "")
        #expect(label("not a date") == "")
    }

    @Test("flyout relative dates follow local midnight and daylight saving")
    func panelCalendarDays() {
        func label(_ iso: String, _ current: String) -> String {
            Transcripts.panelTimestamp(iso, now: Transcripts.date(current)!, calendar: calendar, locale: Locale(identifier: "nl_NL"))
        }
        #expect(label("2026-10-12T22:30:00Z", "2026-10-13T13:00:00Z") == "00:30")
        #expect(label("2026-10-12T21:30:00Z", "2026-10-13T13:00:00Z") == "23:30 - Yesterday")
        // Yesterday is 25 hours long when the clocks go back; it is still one calendar day.
        #expect(label("2026-10-24T22:30:00Z", "2026-10-26T11:00:00Z") == "00:30 - Yesterday")
        // The spring transition has a 23-hour day.
        #expect(label("2026-03-28T23:30:00Z", "2026-03-30T10:00:00Z") == "00:30 - Yesterday")
        #expect(label("2025-12-31T22:30:00Z", "2026-01-01T00:30:00Z") == "23:30 - Yesterday")
    }

    @Test("flyout clock is localized but its numeric date stays Gregorian")
    func panelTimestampLocale() {
        let iso = "2026-04-03T10:49:00Z"
        let label = Transcripts.panelTimestamp(iso, now: now, calendar: calendar, locale: locale)
        #expect(label.replacingOccurrences(of: "\u{202F}", with: " ") == "12:49 PM - 2026-04-03")
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = calendar.timeZone
        #expect(Transcripts.panelTimestamp(iso, now: now, calendar: buddhist, locale: locale).hasSuffix(" - 2026-04-03"))
    }

    @Test("search matches text, app and page, case-insensitively, and marks matches")
    func search() {
        let run = Run(id: "a", text: "Deploy the Orbit gateway", appName: "Mail", place: "Inbox")
        #expect(Transcripts.matches(run, query: "  orbit "))
        #expect(Transcripts.matches(run, query: "MAIL"))
        #expect(Transcripts.matches(run, query: "inbox"))
        #expect(Transcripts.matches(run, query: ""))
        #expect(!Transcripts.matches(run, query: "slack"))
        let text = "Orbit and orbit"
        #expect(Transcripts.highlights(in: text, query: "ORBIT ").map { String(text[$0]) } == ["Orbit", "orbit"])
        #expect(Transcripts.wordCount("  one two\nthree ") == 3)
    }

    @Test("the panel opens on the mode of the newest recording")
    func latestView() {
        let commands = StoredJSON.parse(#"[{"id":"command","created":"2026-09-24T08:00:00Z","source":"voice"}]"#)
        let older = StoredJSON.parse(#"[{"id":"command","created":"2026-09-24T08:00:00Z"},{"id":"dictation","created":"2026-09-24T07:00:00Z"}]"#)
        #expect(Transcripts.latestView(commandHistory: commands, runs: older) == .commands)
        let newer = StoredJSON.parse(#"[{"id":"dictation","created":"2026-09-24T09:00:00Z"}]"#)
        #expect(Transcripts.latestView(commandHistory: commands, runs: newer) == .transcriptions)
        #expect(Transcripts.latestView(commandHistory: nil, runs: nil) == .transcriptions)
    }
}
