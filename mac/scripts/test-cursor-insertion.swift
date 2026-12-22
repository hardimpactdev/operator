import Foundation

@main
struct CursorInsertionTests {
    static var failures = 0

    static func equal<T: Equatable>(_ got: T, _ want: T, _ label: String = "") {
        if got != want {
            failures += 1
            print("FAIL \(label): got \(got), want \(want)")
        }
    }

    static func main() {
        // 1. Mid-sentence detection
        equal(CursorInsertion.continuesSentence(before: ""), false, "empty")
        equal(CursorInsertion.continuesSentence(before: "Hello. "), false, "after period + space")
        equal(CursorInsertion.continuesSentence(before: "Hello! "), false, "after exclamation")
        equal(CursorInsertion.continuesSentence(before: "Really? "), false, "after question")
        equal(CursorInsertion.continuesSentence(before: "First line.\n"), false, "start of new line")
        equal(CursorInsertion.continuesSentence(before: "First line\n   "), false, "indented new line")
        equal(CursorInsertion.continuesSentence(before: "- "), false, "markdown bullet")
        equal(CursorInsertion.continuesSentence(before: "1. "), false, "numbered list")
        equal(CursorInsertion.continuesSentence(before: "I think "), true, "mid-sentence after space")
        equal(CursorInsertion.continuesSentence(before: "I think"), true, "mid-sentence attached")
        equal(CursorInsertion.continuesSentence(before: "Hello, "), true, "after comma")
        equal(CursorInsertion.continuesSentence(before: "First line.\nI think "), true, "second line mid-sentence")

        equal(CursorInsertion.dropsTrailingPeriod(before: "", after: ""), false, "empty after")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: ""), false, "end of line")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: "\nNext line"), false, "before newline")
        equal(CursorInsertion.dropsTrailingPeriod(before: "Hello. ", after: "Next sentence."), false, "between two sentences")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: "is good."), true, "mid-sentence before word")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: "Mealou is good."), true, "mid-sentence before proper noun")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: "."), true, "right before period")
        equal(CursorInsertion.dropsTrailingPeriod(before: "I think ", after: ", and then"), true, "right before comma")
        equal(CursorInsertion.dropsTrailingPeriod(before: "", after: "is good."), true, "start of line before lowercase continuation")

        // 2. Full apply() matrix using live macOS NSSpellChecker + NLTagger + Dictionary protectedWords
        let dict: Set<String> = ["Mealou", "Hauzer", "Qwen", "Conn"]
        func ins(_ text: String, _ before: String, _ after: String, lang: String? = "en") -> String {
            CursorInsertion.apply(text, context: CursorContext(before: before, after: after), language: lang, protectedWords: dict)
        }

        equal(ins("Hello world.", "", ""), "Hello world.", "empty field")
        equal(ins("How are you?", "Hello. ", ""), "How are you?", "after period + space")
        equal(ins("How are you?", "Hello.", ""), " How are you?", "after period no space")
        equal(ins("This model.", "I think ", " is good."), "this model", "mid-sentence both spaces present")
        equal(ins("This model.", "I think ", "is good."), "this model ", "space before, none after")
        equal(ins("This model.", "I think", " is good."), " this model", "none before, space after")
        equal(ins("This model.", "I think", "is good."), " this model ", "no spaces either side")
        equal(ins("This works.", "I think ", "."), "this works", "right before period: no double period, no space before period")
        equal(ins("This works.", "I think ", ", and then"), "this works", "right before comma: no space before comma")
        equal(ins("Maybe.", "I think (", ")"), "maybe", "inside parentheses: no outer spaces")
        equal(ins("Something.", "He said \"", "\""), "something", "inside quotes: no outer spaces")
        equal(ins("This is great.", "I think ", ""), "this is great.", "unfinished tail keeps final period")
        equal(ins("The new pipeline.", "", " works really well."), "The new pipeline", "start before lowercase keeps cap, drops period")

        // 3. Proper nouns, Dictionary words, contractions, and Dutch vs English rules
        equal(ins("I agree.", "I think ", " with you."), "I agree", "keeps pronoun I capitalized")
        equal(ins("I'm ready.", "I think ", " now."), "I'm ready", "keeps I'm capitalized")
        equal(ins("Don't worry.", "I think ", " about it."), "don't worry", "lowercases English contraction")
        equal(ins("Mealou works.", "I think ", " really well."), "Mealou works", "keeps Dictionary word capitalized")
        equal(ins("Mealou's search.", "I think ", " is fast."), "Mealou's search", "keeps Dictionary possessive capitalized")
        equal(ins("API keys.", "Check the ", " here."), "API keys", "keeps acronym capitalized")
        equal(ins("GitHub actions.", "Look at ", " now."), "GitHub actions", "keeps mixed-case word capitalized")
        equal(ins("Amsterdam and Rotterdam.", "Next week I am going to ", " for a conference."), "Amsterdam and Rotterdam", "keeps city proper noun capitalized")
        equal(ins("Monday morning.", "Let's meet on ", " at the office."), "Monday morning", "keeps English weekday capitalized")
        equal(ins("Google built it.", "I think ", " last year."), "Google built it", "keeps NER organization capitalized")
        equal(ins("Apple announced it.", "Yesterday ", " at the keynote."), "Apple announced it", "keeps ambiguous NER organization capitalized")
        equal(ins("Mark sent the file.", "Earlier today ", " to the team."), "Mark sent the file", "keeps contextual NER personal name capitalized")
        equal(ins("Mark it as done.", "Please ", " when finished."), "mark it as done", "lowercases verb Mark in context")
        equal(ins("Dit vanavond nog even.", "Ik denk dat we ", " moeten testen.", lang: "nl"), "dit vanavond nog even", "lowercases Dutch mid-sentence")
        equal(ins("Utrecht en Amsterdam.", "Volgende week ga ik naar ", " met de trein.", lang: "nl"), "Utrecht en Amsterdam", "keeps Dutch cities capitalized")
        equal(ins("Maandag ochtend.", "Laten we afspreken op ", " op kantoor.", lang: "nl"), "maandag ochtend", "lowercases Dutch weekday")
        equal(ins("Nederland is mooi.", "Ik woon in ", " al jaren.", lang: "nl"), "Nederland is mooi", "keeps Dutch country capitalized")

        // 4. Punctuation preservation & sentence boundaries
        equal(ins("Wait, are you sure?", "I think ", " it works."), "wait, are you sure?", "keeps question mark")
        equal(ins("So fast!", "I think ", " right now."), "so fast!", "keeps exclamation")
        equal(ins("Wait...", "I think ", " maybe."), "wait...", "keeps ellipsis")
        equal(ins("For example, e.g.", "Use tools ", " here."), "for example, e.g.", "keeps abbreviation period")
        equal(ins(".", "I think ", " more"), ".", "does not erase standalone period")
        equal(ins("Middle sentence.", "Hello. ", "Next sentence."), "Middle sentence. ", "new sentence between sentences keeps cap+period and adds trailing space")
        equal(ins("Middle sentence.", "Hello.", " Next sentence."), " Middle sentence.", "new sentence right after period adds leading space")
        equal(ins("Second line.", "First line.\n", ""), "Second line.", "start of new line keeps cap+period, no leading space")
        equal(ins("First item.", "- ", ""), "First item.", "after bullet keeps cap+period")
        equal(ins("Test.", "foo/", "bar"), "test ", "after slash no leading space")

        // 5. UTF-16 emoji slicing safety
        let emoji = "Hello 👋🌍 world"
        // "Hello " = 6, "👋" = 2 UTF-16 units (6..<8), "🌍" = 2 UTF-16 units (8..<10)
        equal(CursorReader.sliceUTF16(emoji, start: 0, end: 7), "Hello ", "splits mid-surrogate safely at end")
        equal(CursorReader.sliceUTF16(emoji, start: 7, end: 16), "🌍 world", "splits mid-surrogate safely at start")

        if failures > 0 {
            print("cursor-insertion checks: \(failures) FAILED")
            exit(1)
        }
        print("cursor-insertion checks: all passed")
    }
}
