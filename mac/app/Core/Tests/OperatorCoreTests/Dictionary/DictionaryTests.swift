import Foundation
import Testing
@testable import OperatorCore

private let t3 = AppRef(id: "com.t3tools.t3code", name: "T3 Code")
private let mail = AppRef(id: "com.apple.mail", name: "Mail")
private let noApps = DictionaryApps.none

private func change(_ text: String, _ apps: DictionaryApps, _ scope: AppRef?, _ values: [String]) throws -> DictionaryWords.Change {
    try DictionaryWords.addTerms(text, apps, scope: scope, values).get()
}

private func error<T>(_ result: Result<T, DictionaryWords.DictionaryError>) -> String? {
    if case .failure(let failure) = result { failure.message } else { nil }
}

@Suite("app dictionaries")
struct AppDictionaryTests {
    @Test("existing words stay global and old data reads safely")
    func oldData() {
        #expect(DictionaryWords.wordsFor("Orbit\nRooms", DictionaryApps(stored: nil)) == ["Orbit", "Rooms"])
        let stored = StoredJSON.parse(#"{"names":{"x":1},"words":{"a":"x","b":[2,"id"]}}"#)
        #expect(DictionaryApps(stored: stored) == DictionaryApps(names: [:], words: ["b": ["id"]]))
    }

    @Test("app words come first and only in their app")
    func appWordsFirst() throws {
        var d = try change("Orbit", noApps, t3, ["Forksmith", "pgbouncer"])
        d = try change(d.text, d.apps, mail, ["Acme"])
        #expect(DictionaryWords.wordsFor(d.text, d.apps, appId: t3.id) == ["Forksmith", "pgbouncer", "Orbit"])
        #expect(DictionaryWords.wordsFor(d.text, d.apps, appId: mail.id) == ["Acme", "Orbit"])
        #expect(DictionaryWords.wordsFor(d.text, d.apps, appId: "com.other") == ["Orbit"])
        #expect(DictionaryWords.wordsFor(d.text, d.apps) == ["Orbit"])
        #expect(DictionaryWords.appScopes(d.text, d.apps) == [
            .init(id: mail.id, name: mail.name, count: 1), .init(id: t3.id, name: t3.name, count: 2),
        ])
    }

    @Test("a word can belong to several apps; removing the last app deletes it")
    func severalApps() throws {
        var d = try change("", noApps, t3, ["Forksmith"])
        d = try change(d.text, d.apps, mail, ["forksmith"])
        #expect(d.apps.words["forksmith"] == [t3.id, mail.id])
        var r = DictionaryWords.removeTerm(d.text, d.apps, scope: t3.id, "Forksmith")
        #expect(DictionaryWords.termsIn(r.text, r.apps, scope: nil) == [])
        #expect(DictionaryWords.termsIn(r.text, r.apps, scope: mail.id) == ["Forksmith"])
        r = DictionaryWords.removeTerm(r.text, r.apps, scope: mail.id, "Forksmith")
        #expect(r.text == "")
        #expect(r.apps == DictionaryApps())
    }

    @Test("global words stay global; adding to all apps drops app tags")
    func globalStaysGlobal() throws {
        let d = try change("Orbit", noApps, t3, ["orbit"])
        #expect(d.note == "“Orbit” is already used in all apps.")
        #expect(DictionaryWords.termsIn(d.text, d.apps, scope: nil) == ["Orbit"])
        let scoped = try change("", noApps, t3, ["Kafka"])
        let global = try change(scoped.text, scoped.apps, nil, ["Kafka"])
        #expect(DictionaryWords.termsIn(global.text, global.apps, scope: nil) == ["Kafka"])
        #expect(global.apps.names == [:])
    }

    @Test("a recording gets every stored word in Operator Dev, app words first")
    func recordingGetsEveryWord() throws {
        #expect(DictionaryWords.recordingLimit == DictionaryWords.storedLimit)
        let globals = (0..<299).map { "global\($0)" }
        var d = try change("", noApps, nil, globals)
        d = try change(d.text, d.apps, t3, ["Forksmith"])
        let words = DictionaryWords.wordsFor(d.text, d.apps, appId: t3.id)
        #expect(words.count == 300)
        #expect(words.first == "Forksmith")
    }

    @Test("setting a word's apps replaces them; none means every app")
    func setApps() throws {
        let d = try change("Orbit", noApps, t3, ["Kafka"])
        var r = DictionaryWords.setWordApps(d.text, d.apps, "kafka", [mail, t3])
        #expect(r.apps.words["kafka"] == [mail.id, t3.id])
        r = DictionaryWords.setWordApps(r.text, r.apps, "Kafka", [])
        #expect(DictionaryWords.termsIn(r.text, r.apps, scope: nil) == ["Orbit", "Kafka"])
        #expect(r.apps == DictionaryApps())
    }

    @Test("renaming keeps the word's place and apps; clashes and empty names are refused")
    func rename() throws {
        let d = try change("Orbit\nT3\nQwen", noApps, t3, ["DLF"])
        let tagged = DictionaryWords.setWordApps(d.text, d.apps, "T3", [t3])
        let r = try DictionaryWords.renameTerm(tagged.text, tagged.apps, from: "T3", to: "  T3   Code ").get()
        #expect(r.name == "T3 Code")
        #expect(r.text == "Orbit\nT3 Code\nQwen\nDLF")
        #expect(r.apps.words["t3 code"] == [t3.id])
        #expect(r.apps.words["t3"] == nil)
        let cased = try DictionaryWords.renameTerm(r.text, r.apps, from: "qwen", to: "QWEN").get()
        #expect(cased.text == "Orbit\nT3 Code\nQWEN\nDLF")
        #expect(error(DictionaryWords.renameTerm(r.text, r.apps, from: "Qwen", to: "orbit")) == "“orbit” is already in the dictionary.")
        #expect(error(DictionaryWords.renameTerm(r.text, r.apps, from: "Qwen", to: "   ")) == "Type a word, or use Delete word.")
        #expect(error(DictionaryWords.renameTerm(r.text, r.apps, from: "Qwen", to: "a, b")) == "A word can't contain a comma.")
    }

    @Test("storage is bounded")
    func bounded() {
        let many = (0..<301).map { "w\($0)" }
        #expect(error(DictionaryWords.addTerms("", noApps, scope: nil, many)) == "The dictionary holds up to 300 words.")
    }

    @Test("words are cleaned like the editor: trimmed, spaces collapsed, 80 characters, no duplicates")
    func cleaning() {
        let long = String(repeating: "x", count: 90)
        #expect(DictionaryWords.terms(" Orbit ,\r\nT3\t\u{A0}Code,,orbit\n\(long)") == ["Orbit", "T3 Code", String(repeating: "x", count: 80)])
    }
}

@Suite("dictionary files")
struct DictionaryFileTests {
    private func merge(_ text: String, _ apps: DictionaryApps, _ file: String) throws -> DictionaryFile.Merge {
        try DictionaryFile.merge(text, apps, file: file).get()
    }

    @Test("an export imports into an empty dictionary as it was")
    func roundTrip() throws {
        let d = try change("Qwen", noApps, t3, ["Forksmith"])
        let file = DictionaryFile.export(d.text, d.apps, app: "Operator Dev", exported: Date(timeIntervalSince1970: 1_790_928_000))
        let parsed = try #require(StoredJSON.parse(file)?.object)
        #expect(parsed["format"] == .string("operator-dictionary"))
        #expect(parsed["version"] == .int(1))
        #expect(parsed["app"] == .string("Operator Dev"))
        #expect(parsed["exported"] == .string("2026-10-02T08:00:00.000Z"))
        let back = try merge("", noApps, file)
        #expect(back.text == d.text)
        #expect(back.apps == d.apps)
        #expect(back.added == 2)
        #expect(back.present == 0)
    }

    @Test("the export file is written as the Tauri app wrote it")
    func exportText() throws {
        let d = try change("Qwen", noApps, t3, ["Forksmith"])
        let file = DictionaryFile.export(d.text, d.apps, app: "Operator", exported: Date(timeIntervalSince1970: 1_790_928_000))
        #expect(file == """
        {
          "format": "operator-dictionary",
          "version": 1,
          "app": "Operator",
          "exported": "2026-10-02T08:00:00.000Z",
          "words": [
            {
              "word": "Qwen"
            },
            {
              "word": "Forksmith",
              "apps": [
                {
                  "id": "com.t3tools.t3code",
                  "name": "T3 Code"
                }
              ]
            }
          ]
        }

        """)
        #expect(DictionaryFile.export("", noApps, app: "Operator", exported: Date(timeIntervalSince1970: 0)).contains(#""words": []"#))
    }

    @Test("merging never removes, reorders or narrows")
    func neverNarrows() throws {
        let d = try change("Orbit\nRooms", noApps, t3, ["Forksmith"])
        let file = """
        {"format":"operator-dictionary","version":1,"words":[
          {"word":"ORBIT","apps":[{"id":"com.apple.mail","name":"Mail"}]},
          {"word":"forksmith"},
          {"word":"Forksmith","apps":[{"id":"com.apple.mail","name":"Mail"}]},
          {"word":" Statamic ,  CMS "},
          {"word":3},{"nope":true},null
        ]}
        """
        let r = try merge(d.text, d.apps, file)
        #expect(r.text == "Orbit\nRooms\nForksmith\nStatamic CMS")
        #expect(r.apps.words == ["forksmith": [t3.id, mail.id]])
        #expect(r.apps.names == [t3.id: t3.name, mail.id: mail.name])
        #expect(r.added == 1)
        #expect(r.present == 3)
        #expect(DictionaryFile.summary(r) == "Added 1 word, 3 already there.")
    }

    @Test("full dictionaries and foreign files")
    func fullAndForeign() throws {
        let full = (0..<(DictionaryWords.storedLimit - 1)).map { "w\($0)" }.joined(separator: "\n")
        let r = try merge(full, noApps, #"{"format":"operator-dictionary","version":1,"words":[{"word":"a"},{"word":"b"}]}"#)
        #expect(r.added == 1)
        #expect(r.full == 1)
        #expect(DictionaryFile.summary(r) == "Added 1 word, 1 word not added: the dictionary holds up to 300.")
        for bad in ["", "not json", "[]", #"{"format":"other","version":1,"words":[]}"#, #"{"format":"operator-dictionary","words":[]}"#] {
            #expect(error(DictionaryFile.merge("", noApps, file: bad)) == "This file is not an Operator dictionary. Choose a file made with Export.")
        }
        #expect(error(DictionaryFile.merge("", noApps, file: #"{"format":"operator-dictionary","version":2,"words":[]}"#))
                == "This dictionary comes from a newer Operator. Update Operator to import it.")
    }

    @Test("summaries count words")
    func summaries() {
        #expect(DictionaryFile.summary(added: 42, present: 3, full: 0) == "Added 42 words, 3 already there.")
        #expect(DictionaryFile.summary(added: 0, present: 0, full: 2) == "Added 0 words, 2 words not added: the dictionary holds up to 300.")
    }
}

@Suite("dictionary state")
struct DictionaryStateTests {
    @Test("dictionary.json round trips and keeps unknown fields")
    func roundTrip() throws {
        var state = DictionaryState(words: "Orbit\nKafka", enabled: false,
                                    apps: DictionaryApps(names: [t3.id: t3.name], words: ["kafka": [t3.id]]),
                                    sync: .init(since: 10, ids: ["orbit": "a"], pendingPuts: ["a"]))
        state.extra["future"] = .string("kept")
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(DictionaryState.self, from: data) == state)
    }

    @Test("a damaged dictionary.json reads as defaults field by field")
    func damaged() throws {
        let state = try JSONDecoder().decode(DictionaryState.self, from: Data(#"{"words":3,"enabled":"yes","apps":[],"sync":{"since":"x"}}"#.utf8))
        #expect(state == DictionaryState())
    }
}
