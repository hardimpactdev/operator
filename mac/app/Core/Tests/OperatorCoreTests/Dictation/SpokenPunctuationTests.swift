import Foundation
import Testing
@testable import OperatorCore

/// Settings → Spoken punctuation: spoken marks between two tokens become characters.
/// Same cases as `test_mobile_cleanup.py` `test_spoken_punctuation`.
@Suite("Spoken punctuation")
struct SpokenPunctuationTests {
    @Test(arguments: [
        ["5 dash 6", "5-6"],
        ["base colon 5", "base:5"],
        ["3 comma 5", "3,5"],
        ["Run pages 5 dash 6.", "Run pages 5-6."],
        ["Set base colon 5 and retry.", "Set base:5 and retry."],
        ["localhost colon 3000", "localhost:3000"],
        ["port 3000 dash 4000", "port 3000-4000"],
        // A number beside a spoken mark never becomes K.
        ["3000 dash 4000", "3000-4000"],
        ["localhost colon 8000", "localhost:8000"],
        ["127.0.0.1 colon 3000", "127.0.0.1:3000"],
        ["user underscore id colon 5", "user_id:5"],
        ["10 colon 30", "10:30"],
        ["v2 dash 3", "v2-3"],
        ["stage 3 dash 4 colon cancer", "stage 3-4 colon cancer"],
        // Marks run after the digit runs.
        ["8 0 0 dash 5 5 5 dash 1 2 1 2", "800-555-1212"],
        ["7 5 3 2 dash 4 8 1 9", "7532-4819"],
        ["7, 5, 3, 2 dash 4, 8, 1, 9", "7532-4819"],
        ["port 8 0 8 0 dash 8 0 9 0", "port 8080-8090"],
        ["localhost colon three zero zero zero", "localhost:3000"],
        // The existing spoken marks are part of the same setting.
        ["0 dot 5 dot 6", "0.5.6"],
        ["feature slash login", "feature/login"],
    ])
    func marks(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        "press the dash key", "a colon", "add a comma here", "the underscore character", "Yes, dash it",
        "a backslash here", "the backslash key", "I need to dash to the store", "make a dash for it",
        "use a colon before the list", "the Oxford comma is great", "press the comma key", "colon cancer screening",
        "the underscore prefix", "insert an em dash here", "we made a mad dash home", "put a comma after that word",
        "a semi colon is fine", "his colon was fine", "Add comma here", "Then dash it out", "a comma, dash or colon",
        "the dash between them", "missing comma before and", "type backslash n",
        // The maintainer's archive.
        "it says hero colon and then the", "Now colon 5", "Now, colon 5.", "do that now dash tomorrow",
        "show the dash dash JSON parameter", "started using the dash M parameter", "Is this an m-dash?",
        "\"base colon 5\" and `5 dash 6`",
        // No commas around a mark (review of PR #36).
        "Use a period, comma, semicolon, or colon.", "Allow letters, numbers, underscore, period, and hyphen.",
        "Escape quotes, backslash, newline, and tab.", "For example, colon cancer screening starts at 45.",
        "That is an Oxford comma, right?", "He has an inflamed colon, unfortunately.",
        "She made a quick dash, grabbing her coat.",
        // comma: only between two numbers.
        "the Oxford comma matters", "fix comma splices", "check comma placement",
        // dash, colon: only beside a number or identifier.
        "had colon surgery last year", "has colon polyps", "early colon cancer", "routine colon screening",
        "make a quick dash home", "buy a front dash cam", "check the car dash lights", "order Door Dash tonight",
        "people dash across the street", "stage 4 colon cancer", "40 yard dash time",
        "Yes, but the mail colon update is not the right repair operation",
        // underscore, backslash: not the verb or a possessive's noun.
        "these results underscore how important it is", "recent events underscore why we need this",
        "let me underscore something important", "your underscore style", "their underscore convention",
        "my underscore var",
        // "one" before a mark is prose.
        "Only one colon per line.", "Just one comma changes the meaning.",
        // Two plain words never join; a hyphen or digit+letter mix on the left is not code.
        "foo backslash bar", "my underscore long underscore name", "my-app colon latest",
        "Gebruik een underscore tussen de woorden.", "De backslash toets werkt niet.", "Windows uses backslash paths.",
        "These findings underscore serious risks.", "40-yard dash time", "early-stage colon cancer", "a 4K dash cam",
        "a last-minute dash home", "python3 dash m pytest",
        // The guard words cover every mark (review of PR #36).
        "I want to underscore 3 points.", "Let me underscore 2 things.", "Put an underscore 1 at the end.",
        "Type a backslash 0.", "Delete the underscore user_id.", "a underscore underscore 1",
        // A spoken number word beside a mark never joins, so no word+digit hybrid appears.
        "page twenty-one dash twenty-two", "two thousand dash 2005", "a hundred dash 200",
        "10 dash one point five", "user_id colon five", "nine colon thirty", "Meet at nine colon thirty.",
        "Read page ten dash eleven.", "five dash ten", "five dash six", "Read page five dash six.",
        "three comma five", "page ten dash nine dash 8", "page 10 dash nine dash eight",
    ])
    func proseStays(_ text: String) {
        #expect(UnitSymbols.format(text) == text)
    }

    @Test func numbersBesideMarks() {
        // "3 comma 000" joins after the quantity pass, so it never becomes "3K".
        #expect(UnitSymbols.format("3 comma 000") == "3,000")
        // A number word beside a mark never joins, with or without Abbreviate units.
        #expect(UnitSymbols.format("nine colon 30", units: false) == "nine colon 30")
        #expect(UnitSymbols.format("10 colon 30", units: false) == "10:30")
    }

    @Test func offLeavesSpokenMarks() {
        for text in ["5 dash 6", "base colon 5", "3 comma 5", "foo backslash bar", "my underscore var",
                     "feature slash login", "0 dot 5 dot 6", "the project's endpointslash operations"] {
            #expect(UnitSymbols.format(text, spokenPunctuation: false) == text)
            #expect(UnitSymbols.format(text, units: false, spokenPunctuation: false) == text)
        }
        // Digit runs and units are not punctuation.
        #expect(UnitSymbols.format("code seven five three two, size 3 terabytes", spokenPunctuation: false) == "code 7532, size 3 TB")
        // Abbreviate units off keeps numbers and units as spoken; spoken punctuation still applies.
        #expect(UnitSymbols.format("base colon 5, 3 terabytes, seven five three two", units: false)
                == "base:5, 3 terabytes, seven five three two")
        #expect(UnitSymbols.format("zero dot five dot six", units: false) == "0.5.6")
    }

    @Test func settingPersistsAndFollowsCleanup() throws {
        for json in ["{}", #"{"spokenPunctuation":"bad"}"#] {
            #expect(try JSONDecoder().decode(Settings.self, from: Data(json.utf8)).spokenPunctuation)
        }
        for enabled in [true, false] {
            var settings = Settings()
            settings.spokenPunctuation = enabled
            var saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
            #expect(saved == settings)
            #expect(saved.extra["spokenPunctuation"] == nil)
            #expect(DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 8 << 30).spokenPunctuation == enabled)
            saved.cleanupEnabled = false
            #expect(!DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 8 << 30).spokenPunctuation)
        }
    }

    @MainActor @Test(arguments: [true, false])
    func everyOutputFollowsTheSetting(_ enabled: Bool) {
        var settings = DictationSettings()
        settings.postProcessing = "none"
        settings.streamText = true
        settings.spokenPunctuation = enabled
        let h = Harness(settings: settings)
        let raw = "Set base colon 5 and push feature slash login"
        let expected = enabled ? "Set base:5 and push feature/login" : raw
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.emit("streamText", ["requestId": .string(id), "text": .string(raw)], .speech)
        #expect(h.c.liveText == expected)
        // Frozen at the recording boundary.
        h.c.settings.spokenPunctuation = !enabled
        h.gesture(.single); h.audio(); h.result(id, raw)
        #expect(h.runs.runs.first?.text == expected)
        #expect(h.commands("paste").last?["text"]?.string == expected)
        #expect(h.runs.runs.first?.review?["spokenPunctuation"]?.bool == enabled)
    }
}
