import Foundation
import Testing
@testable import OperatorCore

/// A temporary folder, removed when the test ends.
final class StorageTempFolder {
    let url: URL
    init() {
        url = FileManager.default.temporaryDirectory.appending(path: "operator-storage-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

func storagePermissions(_ url: URL) throws -> Int {
    try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

@Suite("state store")
struct StateStoreTests {
    @Test("files are written atomically, 0600 in a 0700 folder, and read back")
    func writeRead() throws {
        let temp = StorageTempFolder()
        let store = StateStore(folder: temp.url.appending(path: "state"))
        var settings = Settings()
        settings.microphone = "BuiltIn"
        try store.save(settings)
        try store.save(settings)
        #expect(store.settings() == settings)
        #expect(try storagePermissions(store.url(.settings)) == 0o600)
        #expect(try storagePermissions(store.folder) == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
        #expect(names == ["settings.json"])
    }

    @Test("missing or damaged files read as defaults")
    func defaults() throws {
        let temp = StorageTempFolder()
        let store = StateStore(folder: temp.url)
        #expect(store.settings() == Settings())
        #expect(store.dictionary() == DictionaryState())
        #expect(store.runs() == [])
        #expect(store.commands() == nil)
        for file in [StateFile.settings, .dictionary, .runs] { try store.write(data: Data("{not json".utf8), to: file) }
        #expect(store.settings() == Settings())
        #expect(store.dictionary() == DictionaryState())
        #expect(store.runs() == [])
    }

    @Test("runs are stored without blanks, at most 100")
    func runs() throws {
        let temp = StorageTempFolder()
        let store = StateStore(folder: temp.url)
        let runs = [Run(id: "blank", text: " ")] + (0..<105).map { Run(id: "\($0)", text: "run") }
        let kept = try store.save(runs: runs)
        #expect(kept.count == 100)
        #expect(kept.first?.id == "0")
        #expect(store.runs() == kept)
    }

    @Test("the folder for a bundle")
    func folder() {
        let url = StateStore.folder(home: URL(filePath: "/tmp/home-x"), bundleID: "com.nckrtl.operator")
        #expect(url.path == "/tmp/home-x/Library/Application Support/com.nckrtl.operator/state")
    }
}
