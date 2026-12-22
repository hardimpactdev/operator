// Delete held down (Keyboard/HeldDelete.swift): Apple's timing, and what a word is.
// Run: swiftc Keyboard/HeldDelete.swift scripts/test-held-delete.swift -o /tmp/operator-held-delete-test && /tmp/operator-held-delete-test
import Foundation

var failures = 0
func check(_ condition: Bool, _ message: String) {
    if !condition { failures += 1; print("FAIL: \(message)") }
}

/// What a hold of `seconds` removes: the characters, and the words after them.
func held(_ seconds: Double) -> (characters: Int, words: Int) {
    var characters = 1, words = 0, count = 0  // the touch itself deletes one character
    var time = HeldDelete.firstDelay
    while time <= seconds + 1e-9 {
        if HeldDelete.deletesWords(at: count) { words += HeldDelete.wordsPerRepeat } else { characters += 1 }
        time += HeldDelete.interval(after: count)
        count += 1
    }
    return (characters, words)
}

@main struct Check {
    static func main() {
        // Apple's timing (UIKitCore, iOS 26.2): 0.5 s, then 0.1 s twenty times, then words every 0.35 s.
        check(held(0.3) == (1, 0), "a tap deletes one character: \(held(0.3))")
        check(held(0.5) == (2, 0), "the repeat starts at 0.5 s: \(held(0.5))")
        check(held(1.0) == (7, 0), "then a character every 0.1 s: \(held(1.0))")
        check(held(2.4) == (21, 0), "21 characters in the first 2.4 s: \(held(2.4))")
        check(held(2.5) == (21, 2), "the first two words at 2.5 s: \(held(2.5))")
        check(held(2.8) == (21, 2), "the next come 0.35 s later: \(held(2.8))")
        check(held(2.85) == (21, 4), "at 2.85 s: \(held(2.85))")
        check(held(4.25) == (21, 12), "six words a second from there: \(held(4.25))")

        func length(_ text: String, _ words: Int = 1) -> Int { HeldDelete.length(before: text, words: words) }
        check(length("hello world") == 5, "a word")
        check(length("hello world ") == 6, "with the space after it")
        check(length("hello world. ") == 7, "and its punctuation")
        check(length("hello world", 2) == 11, "two words, with the space between")
        check(length("one two three", 2) == 9, "two of three words leave the first and its space")
        check(length("can't") == 5 && length("Nick\u{2019}s") == 6, "an apostrophe is part of a word")
        check(length("in 2026") == 4, "digits are a word")
        check(length("goed 😀😀") == 2, "a run of emoji is a word of its own")
        check(length("goed 😀😀", 2) == 7, "then the word before it")
        check(length("regel een\nregel twee", 2) == 10, "across a line break")
        check(length("") == 0 && length("   ") == 3, "nothing, or only what is there")
        check(length("één") == 3, "accents")
        check(length("woord", 5) == 5, "no more than there is")

        print(failures == 0 ? "held delete: ok" : "held delete: \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
