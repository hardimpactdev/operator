import Foundation
import Testing
@testable import OperatorPlatform

@Suite("Installed app icon resources")
struct AppIconResourceTests {
    @Test("reads named icons and sees a replaced resource and plist at the same path")
    func replacement() throws {
        let app = FileManager.default.temporaryDirectory.appending(path: "icon-\(UUID()).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let resources = app.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        func plist(_ name: String) throws {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIconFile": name], format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"), options: .atomic)
        }
        try plist("Icon")
        let first = Data([1, 2, 3]), next = Data([4, 5, 6])
        try first.write(to: resources.appending(path: "Icon.icns"))
        #expect(AppIconResource.data(at: app) == first)
        try next.write(to: resources.appending(path: "Icon.icns"), options: .atomic)
        #expect(AppIconResource.data(at: app) == next)
        try plist("New.png")
        try first.write(to: resources.appending(path: "New.png"))
        #expect(AppIconResource.data(at: app) == first)
        try plist("Missing")
        #expect(AppIconResource.data(at: app) == nil)
    }
}
