import Foundation

/// Every emoji of the emoji view, with the words its search matches: Dictionaries/emoji_catalog.tsv
/// (Unicode's emoji list and order, CLDR's Dutch and English names and keywords; built by
/// Dictionaries/tools/build_emoji_catalog.py). Read once, when the emoji view first opens.
@MainActor
enum EmojiCatalog {
    private struct Entry {
        let emoji: String
        /// The words, with a space before and after each, so a whole word and a word's start can
        /// both be found with one substring search.
        let names: String
        let keywords: String
        let nameCount: Int
    }

    private static let sectionOrder: [(id: String, label: String, symbol: String)] = [
        ("smileys", "Smileys & People", "face.smiling"), ("nature", "Animals & Nature", "leaf"),
        ("food", "Food & Drink", "fork.knife"), ("activity", "Activity", "sportscourt"),
        ("travel", "Travel & Places", "car"), ("objects", "Objects", "lightbulb"),
        ("symbols", "Symbols", "heart"), ("flags", "Flags", "flag"),
    ]

    private static let entries: [(section: String, entry: Entry)] = {
        guard let path = Bundle.main.path(forResource: "emoji_catalog", ofType: "tsv"),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return parse(text, emojiVersion: supportedVersion)
    }()

    /// The newest emoji version this iOS draws: 17.0 came with iOS 26.4.
    private static var supportedVersion: Double {
        if #available(iOS 26.4, *) { return 17.0 }
        return 16.0
    }

    private static func parse(_ text: String, emojiVersion: Double) -> [(section: String, entry: Entry)] {
        var result: [(String, Entry)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 5 else { continue }
            if let since = Double(parts[2]), since > emojiVersion { continue }
            let names = parts[3].split(separator: " ")
            result.append((String(parts[0]), Entry(emoji: String(parts[1]), names: " " + parts[3] + " ",
                                                   keywords: " " + parts[4] + " ", nameCount: names.count)))
        }
        return result
    }

    /// The emoji view's sections: Apple's eight, each in Unicode's order.
    static let categories: [EmojiCategory] = sectionOrder.map { section in
        EmojiCategory(id: section.id, label: section.label, symbol: section.symbol,
                      emoji: entries.filter { $0.section == section.id }.map(\.entry.emoji))
    }

    /// The same sections for the grid.
    static let sections: [EmojiGridView.Section] = categories.map {
        EmojiGridView.Section(id: $0.id, label: $0.label, emoji: $0.emoji)
    }

    static var count: Int { entries.count }

    /// The words of a query: lowercase, without accents.
    static func words(_ query: String) -> [String] {
        query.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Up to 60 emoji for `query`, in Dutch and English. Every word of the query must start a name
    /// or keyword. Whole words and names rank first, then the emoji used most recently, then
    /// short names ("red heart" before "heart with arrow"), then Unicode's order.
    static func search(_ query: String, recent: [String]) -> [String] {
        let query = words(query)
        guard !query.isEmpty else { return [] }
        var hits: [(score: Int, recent: Int, names: Int, order: Int, emoji: String)] = []
        for (order, item) in entries.enumerated() {
            let entry = item.entry
            var score = 0
            for word in query {
                let start = " " + word, whole = start + " "
                let match = entry.names.contains(whole) ? 4 : entry.keywords.contains(whole) ? 3
                    : entry.names.contains(start) ? 2 : entry.keywords.contains(start) ? 1 : 0
                if match == 0 { score = 0; break }
                score += match
            }
            guard score > 0 else { continue }
            hits.append((score, recent.firstIndex(of: entry.emoji) ?? 99, entry.nameCount, order, entry.emoji))
        }
        hits.sort { ($1.score, $0.recent, $0.names, $0.order) < ($0.score, $1.recent, $1.names, $1.order) }
        return hits.prefix(60).map(\.emoji)
    }
}
