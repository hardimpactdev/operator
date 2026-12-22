import Foundation

/// Delete held down, after Apple's keyboard (UIKitCore in iOS 26.2: `_UIKeyboardStateManager`
/// `startAutoDeleteTimer`, `completeHandleAutoDelete`, `deleteFromInputWithFlags:`).
///
/// Apple's rules:
/// - The touch deletes one character.
/// - After 0.5 s the repeat starts: one character every 0.1 s, twenty times.
/// - From the twenty-first repeat it deletes two words at a time, every 0.35 s.
///
/// So holding delete removes 21 characters in the first 2.4 s and then about six words a second.
enum HeldDelete {
    static let firstDelay: TimeInterval = 0.5
    static let characterInterval: TimeInterval = 0.1
    static let wordInterval: TimeInterval = 0.35
    /// Repeats that delete one character, before the words start.
    static let characterRepeats = 20
    static let wordsPerRepeat = 2

    /// Repeat number `count` (0 is the first) deletes words, not a character.
    static func deletesWords(at count: Int) -> Bool { count >= characterRepeats }

    /// How long after repeat number `count` the next one comes.
    static func interval(after count: Int) -> TimeInterval {
        count >= characterRepeats ? wordInterval : characterInterval
    }

    /// How many characters `words` words back from the end of `before` are: for each word, the
    /// spaces and punctuation after it, then the word itself. A run of emoji or other symbols
    /// counts as a word of its own.
    static func length(before: String, words: Int) -> Int {
        let characters = Array(before)
        var index = characters.count
        for _ in 0..<words {
            while index > 0, kind(characters[index - 1]) == .separator { index -= 1 }
            guard index > 0 else { break }
            let word = kind(characters[index - 1])
            while index > 0, kind(characters[index - 1]) == word { index -= 1 }
        }
        return characters.count - index
    }

    private enum Kind { case letters, symbols, separator }

    private static func kind(_ character: Character) -> Kind {
        if character.isLetter || character.isNumber || character == "'" || character == "\u{2019}" { return .letters }
        if character.isWhitespace || character.isPunctuation { return .separator }
        return .symbols
    }
}
