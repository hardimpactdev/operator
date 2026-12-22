import Foundation
import Testing
@testable import OperatorCore

private let mail = AppRef(id: "com.apple.mail", name: "Mail")
private let messages = AppRef(id: "com.apple.MobileSMS", name: "Messages")
private let apps = DictionaryApps(names: [mail.id: "Mail", messages.id: "Messages"],
                                  words: ["sanne": [mail.id, messages.id], "pieter": [mail.id]])
private let text = "Operator\nSanne\nPieter\nOrbit"

@Suite("Dictionary page")
struct DictionaryEditingTests {
    @Test("the filter shows all words, every-app words, or one app's words, with the texts")
    func listing() {
        let all = DictionaryListing(text, apps, filter: .all)
        #expect(all.terms == ["Operator", "Sanne", "Pieter", "Orbit"])
        #expect(all.meta == "4 words · 2 used in every app")
        #expect(all.hint == "Click a word to rename it or choose its apps")
        #expect(all.prompt == "Add…")
        #expect(all.options.map(\.title) == ["All words", "Every app", "Mail", "Messages"])
        #expect(all.options.map(\.count) == [4, 2, 2, 1])

        let every = DictionaryListing(text, apps, filter: .every)
        #expect(every.terms == ["Operator", "Orbit"])
        #expect(every.meta == "2 used in every app")
        #expect(every.hint == "New words here are used in every app")

        let inMail = DictionaryListing(text, apps, filter: .app(mail))
        #expect(inMail.terms == ["Sanne", "Pieter"])
        #expect(inMail.count == 2)
        #expect(inMail.meta == "2 only in Mail · Mail dictations also use the 2 words for every app")
        #expect(inMail.hint == "New words here are used only in Mail")
        #expect(inMail.prompt == "Add a word for Mail…")
        #expect(DictionaryListing("", .none, filter: .all).prompt == "Add a name or phrase")
    }

    @Test("an app without words yet is in the menu while it is the filter")
    func chosenAppInMenu() {
        let safari = AppRef(id: "com.apple.Safari", name: "Safari")
        let listing = DictionaryListing(text, apps, filter: .app(safari))
        #expect(listing.options.last == .init(filter: .app(safari), title: "Safari", count: 0))
        #expect(listing.terms.isEmpty)
    }

    @Test("adding and removing under a filter keeps the other words")
    func setTermsUnderFilter() throws {
        // Added under Mail: the new word is Mail's.
        var change = try DictionaryWords.setTerms(text, apps, filter: .app(mail), ["Sanne", "Pieter", "Anna"]).get()
        #expect(DictionaryWords.appsOf(change.apps, "Anna") == [mail.id])
        #expect(DictionaryWords.terms(change.text) == ["Operator", "Sanne", "Pieter", "Orbit", "Anna"])
        // Removed under Mail: Sanne keeps Messages, Pieter (only Mail) is deleted.
        change = try DictionaryWords.setTerms(change.text, change.apps, filter: .app(mail), ["Anna"]).get()
        #expect(DictionaryWords.appsOf(change.apps, "Sanne") == [messages.id])
        #expect(!DictionaryWords.terms(change.text).contains("Pieter"))
        // Under Every app: a new word is global, a removed one deleted; app words stay.
        change = try DictionaryWords.setTerms(change.text, change.apps, filter: .every, ["Orbit", "Vault"]).get()
        #expect(DictionaryWords.terms(change.text) == ["Sanne", "Orbit", "Anna", "Vault"])
        #expect(DictionaryWords.appsOf(change.apps, "Vault").isEmpty)
    }

    @Test("a word for every app added under an app filter stays global, with the note")
    func globalStaysGlobal() throws {
        let change = try DictionaryWords.setTerms(text, apps, filter: .app(mail), ["Sanne", "Pieter", "operator"]).get()
        #expect(DictionaryWords.appsOf(change.apps, "Operator").isEmpty)
        #expect(change.note == "“Operator” is already used in all apps.")
    }

    @Test("the 300-word cap refuses the change with the message")
    func cap() {
        let full = (1...300).map { "w\($0)" }
        let result = DictionaryWords.setTerms(full.joined(separator: "\n"), .none, filter: .all, full + ["one more"])
        guard case .failure(let error) = result else { Issue.record("expected the cap"); return }
        #expect(error.message == "The dictionary holds up to 300 words.")
        #expect(DictionaryListing(full.joined(separator: "\n"), .none, filter: .all).full == "The dictionary is full (300 words).")
    }

    @Test("the model renames, changes apps, deletes, imports and exports")
    @MainActor func model() throws {
        let model = DictionaryModel(store: nil, state: DictionaryState(words: text, apps: apps))
        #expect(try model.rename("Pieter", to: "Piet").get() == "Piet")
        #expect(model.apps(of: "Piet") == [mail.id])
        #expect(model.terms == ["Operator", "Sanne", "Piet", "Orbit"])
        guard case .failure(let error) = model.rename("Piet", to: "orbit") else { Issue.record("expected a refusal"); return }
        #expect(error.message == "“orbit” is already in the dictionary.")
        model.setApps(of: "Piet", [])
        #expect(model.apps(of: "Piet").isEmpty)
        model.setApps(of: "Orbit", [messages])
        #expect(model.apps(of: "Orbit") == [messages.id])
        model.delete("Sanne")
        #expect(model.terms == ["Operator", "Piet", "Orbit"])
        model.setTerms(["Operator", "Piet", "Orbit", "Vault"], filter: .all)
        #expect(model.terms.last == "Vault")

        let file = model.exportFile(exported: Date(timeIntervalSince1970: 0))
        let other = DictionaryModel(store: nil, state: DictionaryState(words: "Operator\nAnna"))
        let imported = other.importFile(file)
        #expect(imported == ("Added 3 words, 1 already there.", true))
        #expect(other.terms == ["Operator", "Anna", "Piet", "Orbit", "Vault"])
        #expect(other.apps(of: "Orbit") == [messages.id])
        #expect(other.importFile("{}") == (DictionaryFile.notDictionary, false))
        #expect(other.importFile(#"{"format":"operator-dictionary","version":2,"words":[]}"#) == (DictionaryFile.newerVersion, false))
    }
}

@Suite("app chooser")
struct AppChoicesTests {
    @Test("recent apps first, then installed apps by name, without doubles")
    func choices() {
        let runs = [Run(id: "1", text: "a", appId: "com.apple.Terminal", appName: "Terminal"),
                    Run(id: "2", text: "b", appId: mail.id, appName: "Mail"),
                    Run(id: "3", text: "c", appId: "com.apple.Terminal", appName: "Terminal"),
                    Run(id: "4", text: "d")]
        let installed = [AppRef(id: "net.whatsapp.WhatsApp", name: "WhatsApp"), mail, AppRef(id: "com.apple.Safari", name: "Safari")]
        let choices = AppChoices.choices(recent: runs, installed: installed)
        #expect(choices.map(\.name) == ["Terminal", "Mail", "Safari", "WhatsApp"])
    }

    @Test("four offered without a search, eight with one, never a chosen app")
    func offered() {
        let choices = (1...12).map { AppRef(id: "app\($0)", name: "App \($0)") }
        #expect(AppChoices.offered(choices, chosen: ["app1"], query: "").map(\.id) == ["app2", "app3", "app4", "app5"])
        #expect(AppChoices.offered(choices, chosen: [], query: " app ").count == 8)
        #expect(AppChoices.offered(choices, chosen: ["app1"], query: "APP 1").map(\.id) == ["app10", "app11", "app12"])
        #expect(AppChoices.names([mail], [mail.id: "Apple Mail"])[mail.id] == "Apple Mail")
    }
}

@Suite("dictionary export file")
struct DictionaryExportTests {
    @Test("export never overwrites: Operator Dictionary.json, then  2,  3")
    func neverOverwrites() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "operator-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try DictionaryExport.write("a", to: folder)
        let second = try DictionaryExport.write("b", to: folder)
        let third = try DictionaryExport.write("c", to: folder)
        #expect(first.lastPathComponent == "Operator Dictionary.json")
        #expect(second.lastPathComponent == "Operator Dictionary 2.json")
        #expect(third.lastPathComponent == "Operator Dictionary 3.json")
        #expect(try String(contentsOf: first, encoding: .utf8) == "a")
        #expect(DictionaryExport.savedNote(words: 12, url: second) == "Saved 12 words to \(folder.lastPathComponent)/Operator Dictionary 2.json.")
        #expect(DictionaryExport.savedNote(words: 1, url: first).hasPrefix("Saved 1 word to "))
    }
}
