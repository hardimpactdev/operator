import Foundation

/// Read the installed bundle's icon without Bundle or IconServices' metadata caches.
public enum AppIconResource {
    public static func data(at app: URL) -> Data? {
        guard let plist = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let name = info["CFBundleIconFile"] as? String, !name.isEmpty else { return nil }
        let resources = app.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        let file = resources.appending(path: name)
        let candidates = file.pathExtension.isEmpty ? [file.appendingPathExtension("icns"), file] : [file]
        return candidates.lazy.compactMap { try? Data(contentsOf: $0) }.first
    }
}
