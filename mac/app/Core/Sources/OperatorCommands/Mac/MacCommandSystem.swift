import AppKit
import CoreGraphics
import Foundation
import OperatorCore
import OperatorPlatform

/// The macOS side of commands (port of `navigation.rs`'s inventory and opening, `displays.rs`
/// and `rooms.rs`'s CLI): installed apps with aliases and versions, connected displays, Rooms.
@MainActor
public final class MacCommandSystem: CommandSystem {
    private var apps = InstalledApps()
    private let home: URL

    /// `home`: where Rooms' CLI lives (`~/.local/bin/rooms`).
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    public func inventory(refresh: Bool) async throws -> Inventory {
        // Sync now: a new list instead of the five-minute one.
        if refresh { apps = InstalledApps() }
        let installed = apps
        let rooms = roomsCLI
        async let scanned = Task.detached { Self.choices(installed.list()) }.value
        async let listed = Task.detached { Self.rooms(cli: rooms) }.value
        let displays = Self.displays()
        return Inventory(apps: await scanned, displays: displays, rooms: await listed)
    }

    public func openApp(_ appId: String) async throws {
        // Several apps can share one bundle ID (TinyWeb site wrappers such as X.app and Orbit.app):
        // opening by path would switch to whichever copy the list kept, so a frontmost instance with
        // that ID already counts.
        // A recording-start app can live outside the scanned folders. If it is already in
        // front, verify that instance through the helper without trying to relaunch it by path.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == appId { return }
        let installed = apps
        try await Task.detached {
            guard let app = installed.app(id: appId) else { throw CommandError("App is no longer installed") }
            let (status, _, error) = try Self.run(URL(fileURLWithPath: "/usr/bin/open"), [app.path.path], timeout: 30)
            if status != 0 { throw CommandError("App launch failed: \(String(error.prefix(400)).jsTrimmed)") }
        }.value
    }

    public func switchRoom(_ room: String) async throws -> StoredJSON {
        guard validRoom(room) else { throw CommandError("Invalid room name") }
        let cli = roomsCLI
        return try await Task.detached {
            guard FileManager.default.fileExists(atPath: cli.path) else { throw CommandError("Rooms is not installed (no ~/.local/bin/rooms)") }
            // Rooms exits non-zero for partial and failed switches; the JSON says which.
            let (_, output, error) = try Self.run(cli, ["switch", room, "--json"], timeout: Rooms.switchTimeout)
            return try Rooms.parseResult(stdout: output, stderr: error)
        }.value
    }

    private var roomsCLI: URL { home.appending(path: ".local/bin/rooms", directoryHint: .notDirectory) }

    // MARK: Apps

    nonisolated static func choices(_ apps: [InstalledApps.App]) -> [AppChoice] {
        apps.map { app in
            let info = (try? Data(contentsOf: app.path.appending(path: "Contents/Info.plist")))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            return AppChoice(id: app.id, name: app.name, aliases: AppAliases.aliases(app.id), version: info?["CFBundleShortVersionString"] as? String)
        }
    }

    // MARK: Rooms

    /// Rooms' rooms (`rooms list --json`); empty when Rooms is missing or does not answer. A room
    /// switch then needs the word "room".
    nonisolated static func rooms(cli: URL) -> [RoomChoice] {
        guard FileManager.default.fileExists(atPath: cli.path),
              let (_, output, _) = try? run(cli, ["list", "--json"], timeout: Rooms.listTimeout) else { return [] }
        return Rooms.parseList(output)
    }

    // MARK: Displays

    /// Connected displays in AppKit points (y grows upward), the pointer's marked.
    static func displays() -> [DisplayChoice] {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.enumerated().compactMap { index, screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let frame = screen.frame
            return DisplayChoice(id: number.stringValue, name: screen.localizedName, containsPointer: pointerInFrame(pointer, frame),
                                 primary: index == 0, builtin: CGDisplayIsBuiltin(number.uint32Value) != 0,
                                 x: frame.origin.x, y: frame.origin.y, width: frame.size.width, height: frame.size.height)
        }
    }

    /// Edges belong to one display only: the left and bottom edge are inside, the right and top outside.
    nonisolated static func pointerInFrame(_ point: CGPoint, _ frame: CGRect) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX && point.y >= frame.minY && point.y < frame.maxY
    }

    // MARK: Processes

    /// Runs a fixed program with fixed arguments (never a shell); kills it after `timeout` seconds.
    nonisolated static func run(_ program: URL, _ arguments: [String], timeout: Double) throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        do { try process.run() } catch { throw CommandError("Could not start \(program.lastPathComponent): \(error.localizedDescription)") }
        // Read while it runs, so a full pipe cannot stall it.
        let outputData = ReadAll(output.fileHandleForReading)
        let errorData = ReadAll(error.fileHandleForReading)
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                process.waitUntilExit()
                throw CommandError(program.lastPathComponent == "rooms" ? "Rooms did not answer within \(Int(timeout)) s" : "\(program.lastPathComponent) did not answer within \(Int(timeout)) s")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return (process.terminationStatus, String(decoding: outputData.wait(), as: UTF8.self), String(decoding: errorData.wait(), as: UTF8.self))
    }

    /// Reads a pipe to its end on another thread.
    private final class ReadAll: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private var data = Data()
        init(_ handle: FileHandle) {
            DispatchQueue.global().async { [self] in
                data = handle.readDataToEndOfFile()
                done.signal()
            }
        }
        func wait() -> Data {
            done.wait()
            return data
        }
    }
}
