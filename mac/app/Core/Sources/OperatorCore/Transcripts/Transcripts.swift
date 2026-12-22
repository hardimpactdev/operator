import Foundation

/// Transcript history rules (`transcripts.ts`, `TranscriptList.tsx`).
public enum Transcripts {
    /// Recent/flyout cache only. TranscriptArchive has no retention cap.
    public static let limit = 100

    /// Stored runs (an array in `runs.json`): valid runs with text, at
    /// most `limit`. Anything that is not an array is no runs.
    public static func runs(from stored: StoredJSON?) -> [Run] {
        Array((stored?.array ?? []).compactMap(Run.init(stored:)).prefix(limit))
    }

    /// What gets stored: blank runs never, and at most `limit`.
    public static func kept(_ runs: [Run]) -> [Run] {
        Array(runs.filter { !$0.text.isJSBlank }.prefix(limit))
    }

    /// A new or updated run goes first; one with the same id is replaced.
    public static func adding(_ run: Run, to runs: [Run]) -> [Run] {
        kept([run] + runs.filter { $0.id != run.id })
    }

    public static func stored(_ runs: [Run]) -> StoredJSON { .array(kept(runs).map(\.stored)) }

    // MARK: Search

    /// The search matches text, app name and page title, case-insensitively.
    public static func matches(_ run: Run, query: String) -> Bool {
        let needle = query.jsTrimmed.lowercased()
        if needle.isEmpty { return true }
        return "\(run.text) \(run.appName ?? "") \(run.place ?? "")".lowercased().contains(needle)
    }

    public static func filter(_ runs: [Run], query: String) -> [Run] {
        runs.filter { matches($0, query: query) }
    }

    /// Ranges to mark in `text` for the trimmed query, case-insensitively, without overlaps.
    public static func highlights(in text: String, query: String) -> [Range<String.Index>] {
        let needle = query.jsTrimmed
        guard !needle.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        while start < text.endIndex, let found = text.range(of: needle, options: [.caseInsensitive], range: start..<text.endIndex) {
            ranges.append(found)
            start = found.upperBound
        }
        return ranges
    }

    /// Words in a transcript.
    public static func wordCount(_ text: String) -> Int { text.jsWords.count }

    // MARK: Days

    /// Consecutive runs that share a day label.
    public struct Day: Sendable, Hashable {
        public var label: String
        public var runs: [Run]
    }

    /// `new Date(iso)` for the ISO 8601 times runs store (with or without fractional seconds).
    public static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        return Dates().parse(iso)
    }

    /// Formatters belong to the preparation that uses them, including its calendar and locale.
    public final class Dates {
        private let calendar: Calendar
        private let locale: Locale
        private let now: Date
        private lazy var today = calendar.startOfDay(for: now)
        private lazy var year = calendar.component(.year, from: now)
        private lazy var fractional: ISO8601DateFormatter = {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser
        }()
        private lazy var plain = ISO8601DateFormatter()
        private var formats: [String: DateFormatter] = [:]

        public init(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) {
            self.calendar = calendar
            self.locale = locale
            self.now = now
        }

        fileprivate func parse(_ iso: String?) -> Date? {
            guard let iso else { return nil }
            return fractional.date(from: iso) ?? plain.date(from: iso)
        }

        private func format(_ date: Date, _ template: String) -> String {
            if let formatter = formats[template] { return formatter.string(from: date) }
            let formatter = DateFormatter()
            if template == "yyyy-MM-dd" {
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.timeZone = calendar.timeZone
                formatter.dateFormat = template
            } else {
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.locale = locale
                formatter.setLocalizedDateFormatFromTemplate(template)
            }
            formats[template] = formatter
            return formatter.string(from: date)
        }

        private func distance(_ date: Date) -> Int? {
            calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day
        }

        private func label(_ date: Date, _ distance: Int) -> String {
            if distance == 0 { return "Today" }
            if distance == 1 { return "Yesterday" }
            if distance < 7 { return format(date, "EEEE") }
            return format(date, calendar.component(.year, from: date) == year ? "MMMMd" : "MMMMdy")
        }

        fileprivate func day(_ iso: String?) -> String {
            guard let date = parse(iso) else { return "Earlier" }
            return label(date, distance(date) ?? 0)
        }

        fileprivate func clock(_ iso: String?) -> String {
            parse(iso).map { format($0, "jmm") } ?? ""
        }

        public func row(_ iso: String?) -> (day: String, clock: String, panel: String) {
            guard let date = parse(iso) else { return ("Earlier", "", "") }
            let diff = distance(date)
            let time = format(date, "jmm")
            return (label(date, diff ?? 0), time, panel(date, diff, time))
        }

        private func panel(_ date: Date, _ diff: Int?, _ time: String) -> String {
            switch diff {
            case 0: return time
            case 1: return time + " - Yesterday"
            default: return time + " - " + format(date, "yyyy-MM-dd")
            }
        }

        fileprivate func panel(_ iso: String?) -> String {
            guard let date = parse(iso) else { return "" }
            return panel(date, distance(date), format(date, "jmm"))
        }
    }

    public static func dayLabel(_ iso: String?, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        Dates(now: now, calendar: calendar, locale: locale).day(iso)
    }

    public static func clock(_ iso: String?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        Dates(calendar: calendar, locale: locale).clock(iso)
    }

    public static func panelTimestamp(_ iso: String?, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        Dates(now: now, calendar: calendar, locale: locale).panel(iso)
    }

    /// Runs grouped under day headers, in their order.
    public static func byDay(_ runs: [Run], now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> [Day] {
        var days: [Day] = []
        let dates = Dates(now: now, calendar: calendar, locale: locale)
        for run in runs {
            let label = dates.day(run.created)
            if days.last?.label == label { days[days.count - 1].runs.append(run) } else { days.append(Day(label: label, runs: [run])) }
        }
        return days
    }

    // MARK: The panel's view

    /// The menu-bar panel's first view without a stored choice (`activity.ts` `lastActivity`): the
    /// mode of the newest recording, a voice command or a dictation.
    public static func latestView(commandHistory: StoredJSON?, runs: StoredJSON?) -> PanelView {
        let commands = (commandHistory?.array ?? []).compactMap(\.object)
        let commandIDs = Set(commands.compactMap { $0["id"]?.string })
        var latest: [(date: Date?, view: PanelView)] = commands
            .filter { $0["source"]?.string == "voice" }
            .map { (date($0["created"]?.string), .commands) }
        for run in (runs?.array ?? []).compactMap(\.object) {
            let isCommand = run["mode"]?.string == "routine" || run["id"]?.string.map(commandIDs.contains) == true
            latest.append((date(run["created"]?.string), isCommand ? .commands : .transcriptions))
        }
        let newest = latest.enumerated().max { a, b in
            let (x, y) = (a.element.date ?? .distantPast, b.element.date ?? .distantPast)
            return x == y ? a.offset > b.offset : x < y
        }
        return newest?.element.view ?? .transcriptions
    }
}
