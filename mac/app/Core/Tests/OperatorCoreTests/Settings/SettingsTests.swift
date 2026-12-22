import Foundation
import Testing
@testable import OperatorCore

@Suite("settings")
struct SettingsTests {
    private func decode(_ json: String) throws -> Settings {
        try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
    }

    @Test("Qwen selection persists and respects its memory gate")
    func cleanupEngine() throws {
        #expect(try decode("{}").cleanupEngine == .qwen)
        #expect(try decode(#"{"cleanupEngine":"unknown"}"#).cleanupEngine == .qwen)
        for engine in CleanupEngine.allCases {
            var settings = Settings()
            settings.cleanupEngine = engine
            settings.server.enabled = true
            let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
            #expect(saved.cleanupEngine == engine)
            let low = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 8 << 30)
            #expect(low.postProcessing == "none")
            let high = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30)
            #expect(high.postProcessing == engine.rawValue)
            #expect(high.server.enabled)
            #expect(high.rewrite)
        }
    }

    @Test("The Metal engine is off until chosen, and the choice persists")
    func cohereMetal() throws {
        #expect(try !decode("{}").cohereMetal)
        var settings = Settings()
        settings.cohereMetal = true
        let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(saved.cohereMetal && DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30).cohereBackend == "metal")
        #expect(DictationSettings(Settings(), dictionaryEnabled: true, memoryBytes: 32 << 30).cohereBackend == nil)
        // The one switch names both engines; each travels in its own request.
        #expect(DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30).cleanupBackend == "metal")
        #expect(DictationSettings(Settings(), dictionaryEnabled: true, memoryBytes: 32 << 30).cleanupBackend == nil)
    }

    @Test("Retired Apple selections migrate to Qwen without changing Off or speech preferences")
    func retiredCleanupEngine() throws {
        for enabled in [true, false] {
            let settings = try decode("""
                {"cleanupEngine":"apple-foundation","cleanupEnabled":\(enabled),"language":"en",
                 "voiceCommands":false,"rewrite":false,"layout":"everywhere","screenContext":true}
                """)
            #expect(settings.cleanupEngine == .qwen)
            #expect(settings.cleanupEnabled == enabled)
            #expect(settings.cleanupSelection == (enabled ? .qwen : nil))
            #expect(settings.language == .english && !settings.voiceCommands)
            #expect(!settings.rewrite && settings.layout == .everywhere && settings.screenContext)
            let saved = try JSONEncoder().encode(settings)
            #expect(!String(decoding: saved, as: UTF8.self).contains("apple-foundation"))
            #expect(try JSONDecoder().decode(Settings.self, from: saved) == settings)
            let request = DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 32 << 30)
            #expect(request.postProcessing == (enabled ? "qwen35-4b" : "none"))
            #expect(request.language == "en" && !request.voiceCommands)
        }
    }

    @Test("Language defaults to auto and Off preserves the engine and cleanup preferences")
    func languageAndCleanupOff() throws {
        for json in ["{}", #"{"language":"nl","cleanupEnabled":"no"}"#, #"{"language":false}"#] {
            let settings = try decode(json)
            #expect(settings.language == .auto)
            #expect(settings.cleanupEnabled)
        }
        var settings = Settings()
        settings.cleanupSelection = .qwen
        settings.rewrite = false
        settings.layout = .everywhere
        settings.profanityFilter = true
        settings.abbreviateUnits = true
        settings.layoutApps = [AppRef(id: "custom.app", name: "Custom")]
        settings.language = .english
        settings.cleanupSelection = nil
        let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(saved == settings)
        #expect(saved.cleanupSelection == nil)
        #expect(saved.cleanupEngine == .qwen)
        #expect(!saved.rewrite && saved.layout == .everywhere && saved.layoutApps == settings.layoutApps)
        let off = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30)
        #expect(off.language == "en" && off.postProcessing == "none")
        #expect(!off.cleanupEnabled && !off.filtersProfanity && !off.abbreviateUnits)
        #expect(saved.profanityFilter && saved.abbreviateUnits)
        settings.cleanupEnabled = true
        #expect(settings.cleanupSelection == .qwen)
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 8 << 30).postProcessing == "none")
        #expect(!settings.rewrite && settings.layout == .everywhere)
        settings.language = .auto
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 32 << 30).language == "auto")
    }

    @Test("defaults are the Tauri app's")
    func defaults() {
        let settings = Settings()
        #expect(settings.recordingSounds)
        #expect(settings.microphone == "")
        #expect(settings.microphoneName == "")
        #expect(settings.shortcut == "double:rightOption")
        #expect(!settings.streamText)
        #expect(settings.rewrite)
        #expect(settings.layout == .apps)
        #expect(settings.layoutApps.map(\.id) == ["com.apple.mail", "net.whatsapp.WhatsApp"])
        #expect(!settings.screenContext)
        #expect(settings.server == ServerSettings())
        #expect(!settings.server.enabled && settings.server.address == "" && settings.server.platform == "")
        #expect(!settings.onboarded)
        #expect(settings.voiceCommands)
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 32 << 30).voiceCommands)
        #expect(settings.panelView == .transcriptions)
    }

    @Test("an empty or damaged file reads as defaults")
    func damaged() throws {
        #expect(try decode("{}") == Settings())
        #expect(try decode("[]") == Settings())
        let wrong = try decode(#"{"recordingSounds":"yes","microphone":3,"shortcut":7,"layout":2,"layoutApps":{},"server":"x","panelView":"other"}"#)
        #expect(wrong == Settings())
    }

    @Test("unknown fields survive a round trip, also inside server")
    func unknownFields() throws {
        let settings = try decode(#"{"rewrite":false,"future":{"a":[1,2.5,"x",null,true]},"server":{"enabled":true,"region":"eu"}}"#)
        #expect(!settings.rewrite)
        #expect(settings.server.enabled)
        #expect(settings.extra["future"] == .object(["a": .array([.int(1), .double(2.5), .string("x"), .null, .bool(true)])]))
        let again = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(again == settings)
        #expect(again.server.extra["region"] == .string("eu"))
    }

    @Test("a signed-in device's token is never written")
    func tokenStaysOut() throws {
        var settings = Settings()
        settings.server.token = "drd_secret"
        settings.server.account = ServerAccount(user: "Nick", team: "Team", device: "Mac")
        let text = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        #expect(!text.contains("drd_secret"))
        settings.server.account = nil
        #expect(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains("drd_secret"))
    }

    @Test("layout: the former switch, the three modes, else apps")
    func layout() {
        #expect(Settings.layout(.bool(true)) == .everywhere)
        #expect(Settings.layout(.bool(false)) == .off)
        #expect(Settings.layout(.string("everywhere")) == .everywhere)
        #expect(Settings.layout(.string("off")) == .off)
        #expect(Settings.layout(.string("apps")) == .apps)
        #expect(Settings.layout(.string("nope")) == .apps)
        #expect(Settings.layout(nil) == .apps)
    }

    @Test("layout apps keep well-formed entries, an empty choice included")
    func layoutApps() {
        let list = StoredJSON.parse(#"[{"id":"a","name":"A"},{"id":1,"name":"B"},null,{"id":"c"}]"#)
        #expect(Settings.layoutApps(list) == [AppRef(id: "a", name: "A")])
        #expect(Settings.layoutApps(.array([])) == [])
        #expect(Settings.layoutApps(.string("x")) == Settings.defaultLayoutApps)
    }

    @Test("shortcut: the former names convert, disabled and invalid values use the default")
    func shortcut() {
        #expect(Settings.shortcut(nil) == "double:rightOption")
        #expect(Settings.shortcut(.int(3)) == "double:rightOption")
        #expect(Settings.shortcut(.string("rightOption")) == "double:rightOption")
        #expect(Settings.shortcut(.string("holdFn")) == "hold:fn")
        #expect(Settings.shortcut(.string("press:control+option+key49")) == "press:control+option+key49")
        #expect(Settings.shortcut(.string("off")) == Settings.defaultShortcut)
        #expect(Settings.shortcut(.string("")) == Settings.defaultShortcut)
        #expect(Settings.shortcut(.string("sometimes:fn")) == Settings.defaultShortcut)
        #expect(Settings.shortcut(.string("double:unknown")) == Settings.defaultShortcut)
        #expect(Settings.shortcut(.string("press:command+key9")) == Settings.defaultShortcut)
        let restored = Settings(json: ["shortcut": .string("off")])
        #expect(restored.json["shortcut"] == .string(Settings.defaultShortcut))
    }

    @Test("setup shows only without onboarding and without transcripts")
    func setup() {
        var settings = Settings()
        #expect(settings.needsSetup(runs: []))
        #expect(!settings.needsSetup(runs: [Run(id: "a", text: "hi")]))
        settings.onboarded = true
        #expect(!settings.needsSetup(runs: []))
    }
}
