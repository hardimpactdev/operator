import Foundation

/// Emoji suggestions for the word being typed (Dictionaries/emoji_<lang>.tsv, from Unicode CLDR's
/// emoji keywords; built by Dictionaries/tools/build_emoji.py), shown in messaging apps as on Apple's
/// keyboard: "goed" → 👍 👏 👌.
@MainActor
enum EmojiSuggestions {
    private static var tables: [Language: [String: [String]]] = [:]

    /// Messaging apps (the keyboard knows its host app, HostAppResolver); other fields with a Send
    /// return key count too.
    static let messagingApps: Set<String> = [
        "net.whatsapp.WhatsApp", "net.whatsapp.WhatsAppSMB", "com.apple.MobileSMS", "ph.telegra.Telegraph",
        "org.whispersystems.signal", "com.tinyspeck.chatlyio", "com.hammerandchisel.discord",
        "com.facebook.Messenger", "com.burbn.instagram", "com.toyopagroup.picaboo", "com.microsoft.skype.teams",
    ]

    /// Up to `max` emojis for `word` (exact keyword first; for four letters or more, the shortest
    /// keyword starting with it), in the current language, then the other.
    static func emojis(for word: String, language: Language, max: Int = 3) -> [String] {
        let w = word.lowercased()
        guard w.count >= 2 else { return [] }
        var found: [String] = []
        for lang in [language, language.other] {
            let table = table(lang)
            var hits = table[w] ?? []
            if hits.isEmpty, w.count >= 4,
               let key = table.keys.filter({ $0.hasPrefix(w) }).min(by: { $0.count < $1.count }) {
                hits = table[key] ?? []
            }
            for emoji in hits where !found.contains(emoji) && found.count < max { found.append(emoji) }
        }
        return found.map(presentation)
    }

    private static func table(_ language: Language) -> [String: [String]] {
        if let table = tables[language] { return table }
        var table: [String: [String]] = [:]
        if let path = Bundle.main.path(forResource: "emoji_\(language.rawValue)", ofType: "tsv"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t")
                guard parts.count == 2 else { continue }
                table[String(parts[0])] = parts[1].split(separator: " ").map(String.init)
            }
        }
        tables[language] = table
        return table
    }

    /// CLDR lists emojis without the emoji presentation selector; characters such as ❤ or ♂ then
    /// render as text, so U+FE0F is added after each one that needs it.
    private static func presentation(_ emoji: String) -> String {
        var scalars: [Unicode.Scalar] = []
        let all = Array(emoji.unicodeScalars)
        for (i, scalar) in all.enumerated() {
            scalars.append(scalar)
            let next = i + 1 < all.count ? all[i + 1] : nil
            if scalar.properties.isEmoji, !scalar.properties.isEmojiPresentation, next?.value != 0xFE0F, scalar.value > 0xFF {
                scalars.append(Unicode.Scalar(0xFE0F)!)
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Frequently used, until the keyboard has its own.
    static let recentStart: [String] = glyphs("😂❤👍🙏😊😍🔥🎉😅🙌👌😘🤔😭✅👀")

    /// One glyph per emoji. A symbol that would draw as text (❤) gets the emoji selector.
    static func glyphs(_ source: String) -> [String] {
        source.map { glyph in
            let text = String(glyph)
            guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
                  scalar.value < 0x3300, scalar.properties.isEmoji, !scalar.properties.isEmojiPresentation else { return text }
            return text + "\u{FE0F}"
        }
    }
}

struct EmojiCategory: Identifiable {
    let id: String
    let label: String
    let symbol: String
    let emoji: [String]
}
