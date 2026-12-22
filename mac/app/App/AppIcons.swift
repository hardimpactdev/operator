import AppKit
import SwiftUI
import DesignKit
import OperatorPlatform
import CryptoKit

/// App icons by bundle ID, for transcript rows and Dictionary words (port of navigation.rs
/// `routine_app_icon`): the installed app's icon, found in the app folders (`InstalledApps`) or by
/// LaunchServices (at most 256). Recheck their installed resources when the flyout opens.
@MainActor @Observable
final class AppIcons {
    static let shared = AppIcons()

    private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var fingerprints: [String: Data] = [:]

    func icon(for id: String) -> NSImage? {
        if let icon = icons[id] { return icon }
        load(id)
        return nil
    }

    func refresh() {
        for id in Set(icons.keys).union(missing) { load(id, refresh: true) }
    }

    private func load(_ id: String, refresh: Bool = false) {
        guard (refresh || !missing.contains(id)), !loading.contains(id), icons[id] != nil || icons.count < 256 else { return }
        loading.insert(id)
        let previous = fingerprints[id]
        #if DEBUG
        let fixture = MacDemo.enabled && id == "com.nckrtl.annotator"
            ? ProcessInfo.processInfo.environment["OPERATOR_UI_ANNOTATOR_ICON_PATH"].map { URL(fileURLWithPath: $0) } : nil
        #else
        let fixture: URL? = nil
        #endif
        Task.detached(priority: .utility) {
            let path = fixture ?? InstalledApps.shared.app(id: id)?.path ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            let resource = path.flatMap { AppIconResource.data(at: $0) }
            let fingerprint = resource.map { Data(SHA256.hash(data: $0)) }
            if let fingerprint, fingerprint == previous {
                await MainActor.run { _ = self.loading.remove(id) }
                return
            }
            // Fetch and rasterize on the worker. Merely finding the URL off-main leaves the
            // IconServices lookup and first image decode on the next SwiftUI frame.
            let bitmap: CGImage? = path.flatMap { path in
                let icon = resource.flatMap(NSImage.init(data:)) ?? NSWorkspace.shared.icon(forFile: path.path)
                var rect = CGRect(x: 0, y: 0, width: 64, height: 64)
                guard let source = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
                      let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.interpolationQuality = .high
                context.draw(source, in: CGRect(x: 0, y: 0, width: 64, height: 64))
                return context.makeImage()
            }
            await MainActor.run {
                self.loading.remove(id)
                guard let bitmap else {
                    self.icons.removeValue(forKey: id)
                    self.fingerprints.removeValue(forKey: id)
                    self.missing.insert(id)
                    return
                }
                self.missing.remove(id)
                self.fingerprints[id] = fingerprint
                self.icons[id] = NSImage(cgImage: bitmap, size: NSSize(width: 32, height: 32))
            }
        }
    }
}

/// An app's icon at `size`, or a quiet tile with a fallback glyph when the app is unknown or not
/// installed (Vault's item icon, without the white plate: app icons bring their own shape).
struct AppIconTile: View {
    let appId: String?
    var appName: String? = nil
    var size: CGFloat = 26
    var fallback: KitIcon = .transcript
    private var icons: AppIcons { .shared }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            if AppIconIdentity.isAnnotator(id: appId, name: appName) {
                // Use the supplied app artwork, including its white plate, in both appearances.
                AnnotatorAppIconArtwork(size: size)
            } else if let appId, let image = icons.icon(for: appId) {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                    // macOS icons carry a margin around their shape; fill the tile with the shape.
                    .scaleEffect(1.18)
            } else {
                ZStack {
                    shape.fill(Color.kitTile)
                    KitIconImage(fallback, size: size * 0.5).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}
