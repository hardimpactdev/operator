import Foundation
import Testing
@testable import OperatorCore

@Suite("Conservative unit symbols")
struct UnitSymbolsTests {
    @Test(arguments: [
        ["3 terabytes, 32 gigabytes and 250 milliseconds.", "3 TB, 32 GB and 250 ms."],
        ["5 kilometers; 2 centimetres; 500 milliliters.", "5 km; 2 cm; 500 mL."],
        ["1 byte, 8 bits, 12 megabits, 12 megabytes, 3 gibibytes.", "1 B, 8 bits, 12 Mbit, 12 MB, 3 GiB."],
        ["+003.00 terabytes, −2,50 volts, 1,000.50 grams, .5 liters.", "+003.00 TB, −2,50 V, 1,000.50 g, .5 L."],
        ["3000 gigabytes and 1e3 kilohertz, 3\u{00a0}TERABYTES.", "3000 GB and 1e3 kHz, 3 TB."],
        ["😀 2 kilowatts\n3 microseconds", "😀 2 kW\n3 µs"],
        ["Already 3 TB, 250 ms and 5 km.", "Already 3 TB, 250 ms and 5 km."],
    ])
    func knownUnits(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        "Give me a second and 2 second chances.",
        "2 bits of advice; 3 bits for the drill",
        "3 meters squared; 5 meters per second; 2 watt-hours; 5 meters/second; 2 kilowatt hours",
        "1/2 meters; version1.2 meters; folder/3 terabytes; 3 gigabytes_file; 3 terabytes.txt",
        "2 grams' worth; 2 grams’ worth", "3 degrees; 5 feet; 4 gallons; 2 tons",
        "`3 terabytes` and ```\n250 milliseconds\n```", "`3 terabytes",
        "\"3 terabytes\"", "“3 terabytes”", "'3 terabytes'", "‘3 terabytes’", "\"3 terabytes",
        "'it's 3 terabytes'", "‘it’s 3 terabytes’",
        "    3 terabytes\n    250 milliseconds", "https://example.com/3%20terabytes",
    ])
    func protectedOrUnsupported(_ input: String) {
        #expect(UnitSymbols.format(input) == input)
    }

    @Test(arguments: [
        ["Yeah, it's one hundred percent better.", "Yeah, it's 100% better."],
        ["three terabytes and a few gigabytes", "3 TB and a few gigabytes"],
        ["One hundred and twenty-five milliseconds, a thousand watts.", "125 ms, 1000 W."],
        ["two point five gigabytes and zero point five liters", "2.5 GB and 0.5 L"],
        ["twenty five percent, 30 percent, 40 per cent, 7.5 Percent", "25%, 30%, 40%, 7.5%"],
        ["two thousand five hundred kilometers", "2500 km"],
        ["one of the three terabytes; one and two terabytes", "one of the 3 TB; 1 and 2 TB"],
        ["fifteen hundred megabytes", "1500 MB"],
    ])
    func numberWords(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        "one of them", "a terabyte", "point five liters",
        "\"one hundred percent\"", "`fifty percent`", "a percent of it",
        "someone hundred percent",
    ])
    func numberWordsLeftAlone(_ input: String) {
        #expect(UnitSymbols.format(input) == input)
    }

    @Test(arguments: [
        ["zero", "0"], ["one", "1"], ["two", "2"], ["three", "3"], ["four", "4"],
        ["five", "5"], ["six", "6"], ["seven", "7"], ["eight", "8"], ["nine", "9"],
        ["One, two, three, four, five.", "1, 2, 3, 4, 5."],
        ["one,two,three,four,and five", "1,2,3,4,and 5"],
        ["one and two and three", "1 and 2 and 3"],
        ["Count: one; two; three; four and five!", "Count: 1; 2; 3; 4 and 5!"],
        ["😀 One. Two? Three!\nFour, five.", "😀 1. 2? 3!\n4, 5."],
        ["I need one apple, two pears and three oranges.", "I need 1 apple, 2 pears and 3 oranges."],
        ["We have zero errors, four tasks and five people.", "We have 0 errors, 4 tasks and 5 people."],
        ["six days, seven hours, eight minutes and nine seconds", "6 days, 7 hours, 8 minutes and 9 seconds"],
        ["one more apple and two more pears", "1 more apple and 2 more pears"],
        ["one can of soup and two boxes", "1 can of soup and 2 boxes"],
        ["one or two of the meters", "1 or 2 of the meters"],
        ["one of two people", "one of 2 people"],
        ["three meters per second; three bits of advice; five percentile", "3 meters per second; 3 bits of advice; 5 percentile"],
        ["one percent.txt", "1 percent.txt"],
        ["one, nineteen, seventy-four, two hundred and three thousand", "1, 19, 74, 203K"],
        ["one apple, two hundred people, three terabytes and five percent", "1 apple, 200 people, 3 TB and 5%"],
        ["the one hundred items and one thousand watts", "the 100 items and 1000 W"],
    ])
    func smallCardinals(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        "one of them; one by one; one another; one in a million; one at a time",
        "No one knows. Each one matters. Every one counts.",
        "the one I wanted; this one; that one; which one; either one; neither one",
        "the other one; the same one; a good one; a bad one; the right one; the wrong one",
        "as one; at one; one and only; one and the same; one or the other",
        "all for one; one for all; one after another; one never knows; one doesn't know",
        "One can try. One should know. One must wait. One is enough. One has to try.",
        "someone; anyone; everyone; one's choice; one’s choice; one-off; one-on-one",
        "one point five; zero point zero one; one two three; five hundred hundred",
        "model one; version two; page three; May four; five May; count = six",
        "folder/one; /two; three.txt; four@example.com; https://example.com/five; www.six.com",
        "`one, two`; ```\nthree and four\n```; \"five\"; “six”; 'seven'; ‘eight’",
        "\"one, two", "`three and four", "    one, two, three\n    four and five",
        "+01.00; −2.50; 0003; 4e5; 200000.00; 200001; 200,001",
    ])
    func smallCardinalGuards(_ input: String) {
        let output = UnitSymbols.format(input)
        #expect(output == input)
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        ["seventy-four", "74"], ["seventy four", "74"], ["Nineteen people, seventy-four seats.", "19 people, 74 seats."],
        ["ten, eleven, twenty and ninety-nine", "10, 11, 20 and 99"],
        ["I counted one hundred and five items.", "I counted 105 items."],
        ["200000 / 200,000 / two hundred thousand", "200K / 200K / 200K"],
        ["200001 / 200,001 / two hundred thousand and one", "200001 / 200,001 / 200001"],
        ["seventy-four and two hundred thousand", "74 and 200K"],
        ["3000 people; 74,000 visitors; 1,000,000 items", "3K people; 74K visitors; 1M items"],
        ["support the two billion parameter model", "support the 2B parameter model"],
        ["two hundred thousand GB; three thousand gigabytes", "200000 GB; 3000 GB"],
        ["two hundred thousand percent, three terabytes and seventy-four", "200000%, 3 TB and 74"],
        ["100 percent and 3 TB; nineteen and 200000", "100% and 3 TB; 19 and 200K"],
        ["200000 percent; 200000 milliseconds; 200000.00 terabytes", "200000%; 200000 ms; 200000.00 TB"],
        ["😀 seventy-four\n200,000", "😀 74\n200K"],
    ])
    func standaloneQuantities(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    @Test(arguments: [
        "one of them; a person; someone; one by one",
        "a hundred times; one in a million; catch twenty-two; twenty four seven",
        "200,001; 200001; 200000.00; 200,000.00; 200000.50; 2e5; +200000; 0200000",
        "ID 200000; account number 200,000; phone 200000; serial: 200000; model seventy-four; version nineteen",
        "2026-11-05; 2000; in 2000; year 3000; two thousand; two thousand and twenty-six",
        "May twenty-four; twenty-four May; twenty four of May; nineteen BC",
        "+31-200000-74; 200000 123456; Qwen3.5; GPT-74; build200000; v200000.0",
        "(200000) 123456; ID: 200000; order #200,000; #200000; count = 200000; count = seventy-four",
        "200000 GB; 200000%; 200000 ms; 3000 GB; 3000 ms; 3000 seconds",
        "folder/200000; /tmp/seventy-four; C:\\200000; seventy-four.txt; https://example.com/200000; www.example.com/seventy-four",
        "seventy-four@example.com; 200000@example.com; https://example.com?q=seventy-four&n=200000",
        "\"seventy-four and 200000\"; “nineteen”; '200,000'; ‘two hundred thousand’",
        "`seventy-four`; ```\n200000\n```", "\"seventy-four", "`200000", "    nineteen and 200000",
        "one point five; two hundred thousand point zero zero; two hundred thousand thousand",
    ])
    func ambiguousOrPreciseQuantities(_ input: String) {
        let output = UnitSymbols.format(input)
        #expect(output == input)
        #expect(UnitSymbols.format(output) == output)
    }

    @Test func numberWordValues() {
        #expect(UnitSymbols.value(["one", "hundred"]) == "100")
        #expect(UnitSymbols.value(["a", "hundred", "and", "five"]) == "105")
        #expect(UnitSymbols.value(["three", "million", "two", "thousand"]) == "3002000")
        #expect(UnitSymbols.value(["nine", "point", "nine", "nine"]) == "9.99")
        #expect(UnitSymbols.value(["one", "thousand", "two", "thousand"]) == nil)
        #expect(UnitSymbols.value(["hundred"]) == nil)
        #expect(UnitSymbols.value(["five", "and"]) == nil)
        #expect(UnitSymbols.value(["two", "point"]) == nil)
    }

    @Test func mixedProseAndQuotes() {
        #expect(UnitSymbols.format("Don't change \"3 terabytes\" but format 3 terabytes.")
                == "Don't change \"3 terabytes\" but format 3 TB.")
    }

    @Test func settingsPersistIndependentlyOfCleanup() throws {
        for json in ["{}", #"{"abbreviateUnits":"bad"}"#] {
            #expect(try JSONDecoder().decode(Settings.self, from: Data(json.utf8)).abbreviateUnits)
        }
        for enabled in [true, false] {
            var settings = Settings()
            settings.abbreviateUnits = enabled
            settings.cleanupEnabled = false
            settings.rewrite = false
            var saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
            #expect(saved == settings)
            #expect(saved.extra["abbreviateUnits"] == nil)
            let mapped = DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 8 << 30)
            #expect(!mapped.cleanupEnabled && !mapped.abbreviateUnits && mapped.postProcessing == "none" && !mapped.rewrite)
            saved.cleanupEnabled = true
            let restored = DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 8 << 30)
            #expect(restored.cleanupEnabled && restored.abbreviateUnits == enabled)
        }
    }

    @MainActor @Test(arguments: ["none", "qwen35-4b"])
    func allDictationOutputs(_ cleanup: String) {
        var settings = DictationSettings()
        settings.postProcessing = cleanup
        settings.server = .init(enabled: true, address: "localhost:12330", token: "test", platform: "https://test.invalid", signedIn: true)
        settings.streamText = true
        let h = Harness(settings: settings)
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.emit("feedback", ["state": "recording"])
        let raw = "one, two and three apples; seventy-four, nineteen, 200,000, 200,001, one hundred percent and three terabytes"
        let formatted = "1, 2 and 3 apples; 74, 19, 200K, 200,001, 100% and 3 TB"
        let cohere: HelperJSON = ["id": "cohere-raw", "stage": "recognition", "output": .string(raw)]
        let qwen: HelperJSON = ["id": "qwen-raw", "stage": "cleanup", "input": .string(raw), "output": .string(raw)]
        for evidence in [cohere, qwen] {
            h.emit("reviewStage", ["requestId": .string(id), "evidence": evidence], .speech)
        }
        h.emit("streamText", ["requestId": .string(id), "text": .string(raw)], .speech)
        #expect(h.c.liveText == formatted)
        #expect(h.c.overlay.text == formatted)
        h.emit("streamText", ["requestId": "stale", "text": "5 terabytes"], .speech)
        #expect(h.c.liveText == formatted)
        #expect(h.c.overlay.text == formatted)
        // Freeze the preference at the recording boundary, even for a programmatic change.
        let cleanupLoads = h.commands("loadCleanup").count
        h.c.settings.abbreviateUnits = false
        h.gesture(.single); h.audio()
        let diagnostics: HelperJSON = ["status": "kept", "model": "qwen35-4b", "diagnostics": [["kept": .string(raw)]]]
        h.result(id, raw, ["cleanup": diagnostics, "recognition": .string(raw)])
        #expect(h.runs.runs.first?.text == formatted)
        #expect(h.uploader.uploads.first?.run.text == formatted)
        #expect(h.commands("paste").last?["text"]?.string == formatted)
        #expect(h.commands("loadCleanup").count == cleanupLoads) // formatting never loads an LLM
        #expect(h.runs.runs.first?.cleanup == DictationRules.runCleanup(diagnostics))
        #expect(h.runs.runs.first?.review?["recognition"]?.string == raw)
        #expect(h.runs.runs.first?.review?["workerFinal"]?.string == raw)
        #expect(h.runs.evidence[0].fields == cohere && h.runs.evidence[1].fields == qwen)
        #expect(h.runs.evidence.last?.fields["input"]?.string == raw)
        #expect(h.runs.evidence.last?.fields["output"]?.string == formatted)
        // The next recording uses Off and copy/history retain the full unit spelling.
        h.emit("pasted", ["requestId": .string(id)])
        h.gesture(.double); h.emit("recording")
        h.emit("streamText", ["requestId": .string(h.recordID), "text": .string(raw)], .speech)
        #expect(h.c.liveText == raw)
        #expect(h.c.overlay.text == raw)
        h.gesture(.single); h.audio()
        h.result(h.transcribeID, raw)
        #expect(h.runs.runs.first?.text == raw)
        #expect(h.uploader.uploads.last?.run.text == raw)
        #expect(h.commands("paste").last?["text"]?.string == raw)
    }

    @MainActor @Test(arguments: [false, true])
    func cleanupGateAppliesToEveryOutput(_ cleanupEnabled: Bool) {
        var saved = Settings()
        saved.cleanupEnabled = cleanupEnabled
        saved.abbreviateUnits = true
        saved.rewrite = false
        var settings = DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 8 << 30)
        settings.streamText = true
        settings.server = .init(enabled: true, address: "localhost:12330", token: "test", platform: "https://test.invalid", signedIn: true)
        let h = Harness(settings: settings)
        let raw = "one, two, three and five apples; seventy-four and 200,000, 100 percent and 3 terabytes"
        let expected = cleanupEnabled ? "1, 2, 3 and 5 apples; 74 and 200K, 100% and 3 TB" : raw
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.emit("streamText", ["requestId": .string(id), "text": .string(raw)], .speech)
        #expect(h.c.liveText == expected)
        h.gesture(.single); h.audio(); h.result(id, raw)
        #expect(h.runs.runs.first?.text == expected)
        #expect(h.uploader.uploads.first?.run.text == expected)
        #expect(h.commands("paste").last?["text"]?.string == expected)
    }

    @MainActor @Test func commandsKeepTheirOriginalWords() async {
        let h = Harness(router: true)
        let raw = "one, two and three; seventy-four, 200000 and 3 terabytes"
        h.loaded(); h.gesture(.command); h.emit("recording")
        h.gesture(.single); h.audio(); h.result(h.transcribeID, raw)
        await h.settle()
        #expect(h.router.routed.first?.text == raw)
        #expect(h.commands("paste").last?["text"]?.string == raw)
    }

    @MainActor @Test func calibrationKeepsItsOriginalWords() async throws {
        let h = Harness()
        h.loaded()
        let take = Task { try await h.c.recordCalibration(keepPrint: "number-formatting") }
        await h.settle()
        h.emit("recording"); h.clock.advance(DictationCoordinator.calibrationSeconds); h.audio()
        let raw = "one, two and three; seventy-four, 200000 and 3 terabytes"
        h.result(h.transcribeID, raw)
        #expect(try await take.value == raw)
        #expect(h.runs.runs.isEmpty && h.uploader.uploads.isEmpty && h.commands("paste").isEmpty)
    }

    // Inputs below are Cohere recognitions from the maintainer's archive or their cleaned forms.
    @Test(arguments: [
        ["Is also looking to cut zero dot seven dot three, I think.", "Is also looking to cut 0.7.3, I think."],
        ["Is also looking to cut 0 dot 7 dot 3, I think.", "Is also looking to cut 0.7.3, I think."],
        ["When I say 0 dot 5 dot 6.", "When I say 0.5.6."],
        ["Upgrade to version two dot twelve dot one.", "Upgrade to version 2.12.1."],
        ["twenty-one dot three", "21.3"],
        ["one dot five gigabytes", "1.5 GB"],
        ["Already 0.5.6.", "Already 0.5.6."],
        ["So why is this wake slash sleeping feature missing?", "So why is this wake/sleeping feature missing?"],
        ["let's add mold slash LLD and then plan", "let's add mold/LLD and then plan"],
        ["Push to feature slash login.", "Push to feature/login."],
        ["You can use and slash or here.", "You can use and/or here."],
        ["the project's endpointslash operations", "the project's endpoint/operations"],
        ["fanning out the operations/slash families.", "fanning out the operations/families."],
        ["get and then v1/slash activities", "get and then v1/activities"],
        ["in-progress/slash working", "in-progress/working"],
        ["src slash app slash main", "src/app/main"],
        ["Or other virtualization, slash container technologies.", "Or other virtualization/container technologies."],
        ["like spawning, slash, minting a VM", "like spawning/minting a VM"],
        ["Let's focus first on six, seven, five, six.", "Let's focus first on 6756."],
        ["Should we also look into task six, seven, seven, one?", "Should we also look into task 6771?"],
        ["The code is seven five three two.", "The code is 7532."],
        ["The code is 7, 5, 3, 2.", "The code is 7532."],
        ["call five five five, one two three four", "call 5551234"],
        ["port eight zero zero zero", "port 8000"],
        // Review of PR #35 (2026-12-09).
        ["Upgrade to v0 dot 5 dot 6.", "Upgrade to v0.5.6."],
        ["0.5 dot 6 dot 7", "0.5.6.7"],
        ["version 1 dot 0 dot 3000", "version 1.0.3000"],
        ["sign-in slash sign-up", "sign-in/sign-up"],
        ["my_feature slash login", "my_feature/login"],
        // Second review of PR #35 (2026-12-09): two digit runs joined by "and"/"or".
        ["Compare task 6, 7, 5, 6 and 6, 7, 7, 1.", "Compare task 6756 and 6771."],
        ["The codes are 7, 5, 3, 2 and 4, 8, 2, 9.", "The codes are 7532 and 4829."],
        ["Check task six, seven, five, six or six, seven, seven, one.", "Check task 6756 or 6771."],
    ])
    func versionsSlashesAndDigitRuns(_ pair: [String]) {
        let output = UnitSymbols.format(pair[0])
        #expect(output == pair[1])
        #expect(UnitSymbols.format(output) == output)
    }

    /// Joined after the quantity passes: spoken digits never become K.
    @Test func spokenDigitsStayExact() {
        #expect(UnitSymbols.format("seven zero zero zero") == "7000")
    }

    @Test(arguments: [
        ["I think number one, two, three, four all sound useful.", "I think number 1, 2, 3, 4 all sound useful."],
        ["So, what's going to be the split then? Like five, five, two?", "So, what's going to be the split then? Like 5, 5, 2?"],
        ["If this works, 1, 2, 3.", "If this works, 1, 2, 3."],
        ["three two one, go", "three two one, go"],
        ["one two", "one two"],
        ["seven, five, three", "7, 5, 3"],
        ["5, 10, 5, 5, 2", "5, 10, 5, 5, 2"],
        ["the dashed circle with the dot in the center", "the dashed circle with the dot in the center"],
        ["go to Dot Omega route; the dot test TLD", "go to Dot Omega route; the dot test TLD"],
        ["one dot", "1 dot"],
        ["use the slash command", "use the slash command"],
        ["Slash commands work.", "Slash commands work."],
        ["Yes, slash commands work.", "Yes, slash commands work."],
        ["Done. Okay, slash commands next.", "Done. Okay, slash commands next."],
        ["Type slash and wait.", "Type slash and wait."],
        ["a backslash here", "a backslash here"],
        ["feature slash", "feature slash"],
        ["They slash prices.", "They slash prices."],
        ["\"seven five three two\" and `zero dot five dot six`", "\"seven five three two\" and `zero dot five dot six`"],
        ["https://example.com/a slash b", "https://example.com/a slash b"],
        // Review of PR #35 (2026-12-09): prose slashes, grouped thousands, lists and suffixed versions.
        ["We should add slash commands.", "We should add slash commands."],
        ["Use hotkeys or slash commands.", "Use hotkeys or slash commands."],
        ["Right now, slash commands are broken.", "Right now, slash commands are broken."],
        ["Add one slash command.", "Add one slash command."],
        ["Type slash slash to comment.", "Type slash slash to comment."],
        ["We don't slash prices.", "We don't slash prices."],
        ["Let's slash the budget.", "Let's slash the budget."],
        ["Put one slash between them.", "Put one slash between them."],
        ["VMs, slash containers", "VMs, slash containers"],
        ["0 dot 5 dot 6-rc1", "0 dot 5 dot 6-rc1"],
        ["1, 2, 3, 1,000", "1, 2, 3, 1,000"],
        ["Values: 1, 5, 2, 2,500", "Values: 1, 5, 2, 2,500"],
        ["Try 1, 2, 4, 8, and 16.", "Try 1, 2, 4, 8, and 16."],
        ["Sizes 1, 2, 4, 8 gigabytes.", "Sizes 1, 2, 4, 8 GB."],
        ["Use 1, 2, 4, 8 percent.", "Use 1, 2, 4, 8%."],
        // Second review of PR #35 (2026-12-09): comma decimals, lists and versions after a blocked prefix.
        ["1,5, 2,5, 4,5", "1,5, 2,5, 4,5"],
        ["2,5, 5,5", "2,5, 5,5"],
        ["1,5 2,5", "1,5 2,5"],
        ["1, 5, 2, 4, 3,5", "1, 5, 2, 4, 3,5"],
        ["Try 1, 2, 4, 8, and 9.", "Try 1, 2, 4, 8, and 9."],
        ["Try 1, 2, 4, 8, and 1,000.", "Try 1, 2, 4, 8, and 1,000."],
        ["Qwen3 dot 5 dot 4", "Qwen3 dot 5 dot 4"],
        ["Python3 dot 12 dot 4", "Python3 dot 12 dot 4"],
        ["release/v0 dot 5 dot 6", "release/v0 dot 5 dot 6"],
        ["app-1 dot 2 dot 3", "app-1 dot 2 dot 3"],
    ])
    func versionsSlashesAndDigitRunsLeftAlone(_ pair: [String]) {
        #expect(UnitSymbols.format(pair[0]) == pair[1])
    }
}
