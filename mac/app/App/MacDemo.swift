#if DEBUG
import SwiftUI
import AppKit
import ScreenCaptureKit
@_spi(Demo) import OperatorCore
import OperatorPlatform
import DesignKit

/// Debug builds only: a demo mode for UI checks and snapshots, after Vault's MacDemo. The real
/// coordinator runs on a channel that goes nowhere; made-up helper events put it in each state.
///
///   OPERATOR_UI_DEMO=1                 no menu-bar item, no helpers; the window opens centred and in front
///   OPERATOR_UI_SCREEN=<page>          setup, transcriptions, dictionary, settings (commands, saved, triggers)
///   OPERATOR_UI_APPEARANCE=light|dark  the window's appearance (default: the system's)
///   OPERATOR_UI_STATUS=<state>         ready (default), loading, downloading, cleanup, recording
///   OPERATOR_UI_NOTICE=<notice>        microphone, keyboard, worker, model
///   OPERATOR_UI_EMPTY=1                no transcripts and no Dictionary words
///   OPERATOR_UI_SEARCH=<text>          (Transcriptions) search for it
///   OPERATOR_UI_OPENAI=1|key|test     (Settings) OpenAI provider, secure entry or session check
///   OPERATOR_UI_SERVER=1               (Settings) the Operator server on
///   OPERATOR_UI_SCROLL=<group>         (Settings) scroll to cleanup, screen, server, api, recent (websites) or about
///   OPERATOR_UI_SCREEN_CONTEXT=1|2     (Settings) screen context on, with a last context (2: permission allowed)
///   OPERATOR_UI_EXPAND=1|<names>       (Settings) open every disclosure, or those named: context, privacy, notices
///   OPERATOR_UI_SIZE=<w>x<h>           the window's content size
///   OPERATOR_UI_SETUP=0|1              hide or show Set up in the sidebar
///   OPERATOR_UI_DICT_FILTER=<app ID>   (Dictionary) show that app's words
///   OPERATOR_UI_DICT_WORD=<word>       (Dictionary) open the word's popover
///   OPERATOR_UI_DICT_SUGGESTIONS=1     (Dictionary) repeated spelling corrections
///   OPERATOR_UI_DICT_NOTE=import|refused (Dictionary) an import's note
///   OPERATOR_UI_LEARN_CORRECTIONS=on   (Dictionary) Learn from corrections on
///   OPERATOR_UI_APPS_CHOOSER=1         (Settings) open Apps with paragraphs and lists' chooser
///   OPERATOR_UI_WEBSITE_PROMPT=<variant> the website approval prompt alone: default, long (long host and site), local (no site)
///   OPERATOR_UI_TEST_CLOSE=1           closes the window after a second and logs whether it was hidden
///   Set up (OPERATOR_UI_MEMORY, …) and the Operator server account (OPERATOR_UI_ACCOUNT): Setup/SetupDemo.swift, Server/ServerDemo.swift
///
/// Nothing here reads or writes Operator's data. `scripts/run-native.sh --snapshots <dir>` captures
/// every page and status card state offscreen in light and dark.
@MainActor
enum MacDemo {
    private static let environment = ProcessInfo.processInfo.environment
    static var snapshotting: Bool { environment["OPERATOR_UI_SNAPSHOT"] != nil }
    // A snapshot or panel fixture must never fall through to live services.
    static var enabled: Bool { DemoStorage.enabled }
    private static var snapshotHost: NSWindow?

    /// Renders our own views offscreen by default; native glass capture is explicitly opt-in.
    static func renderSnapshot() {
        guard let path = environment["OPERATOR_UI_SNAPSHOT"] else { return }
        NSApp.setActivationPolicy(environment["OPERATOR_UI_NATIVE_SNAPSHOT"] == "1" ? .regular : .prohibited)
        let model = AppModel.shared
        let size = environment["OPERATOR_UI_SIZE"]?.split(separator: "x").compactMap { Double($0) }
        let sheetSize: NSSize? = environment["OPERATOR_UI_WEBSITE_PROMPT"].map { NSHostingView(rootView: WebsitePromptDemo.view($0)).fittingSize }
            ?? (environment["OPERATOR_UI_DICT_WORD"] != nil ? NSSize(width: 300, height: 470)
            : environment["OPERATOR_UI_SERVER_TEST"] != nil ? NSSize(width: 420, height: 498)
            : expands("calibration") ? NSSize(width: 520, height: 350)
            : expands("trigger-editor") ? NSSize(width: 560, height: 350) : nil)
        let width = size?.first ?? sheetSize?.width ?? Kit.windowSize.width
        let height = size?.count == 2 ? size![1] : sheetSize?.height ?? Kit.windowSize.height
        let window = NativeSnapshotWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: environment["OPERATOR_UI_NATIVE_SNAPSHOT"] == "1" ? [.titled, .fullSizeContentView] : [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSApp.appearance
        let host = NSHostingView(rootView: snapshotContent(model).defaultAppStorage(DemoStorage.defaults).frame(width: width, height: height))
        host.sizingOptions = []
        window.contentView = host
        snapshotHost = window
        if environment["OPERATOR_UI_NATIVE_SNAPSHOT"] == "1" {
            _ = PanelsDemo.start()
            // Review captures use the production host, including its full-size content bounds.
            if environment["OPERATOR_UI_REVIEW"] == "1", environment["OPERATOR_UI_PANELS"] == nil,
               let run = model.history.dictations.first {
                model.reviewWindows.open(run.id, history: model.history)
                if let review = model.reviewWindows.windows[run.id] {
                    renderNativeWindow(window: review, model: model, path: path)
                    return
                }
            }
            renderNativeWindow(window: PanelsDemo.snapshotWindow ?? window, model: model, path: path)
            return
        }
        _ = PanelsDemo.start()
        PanelsDemo.snapshotWindow?.contentView?.layoutSubtreeIfNeeded()
        Task {
            try? await Task.sleep(for: .seconds(4))
            let front = PanelsDemo.snapshotWindow ?? NSApp.windows.first { $0.title == "Sign in to Operator" } ?? window
            guard let view = front.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                fputs("snapshot: no view bitmap\n", stderr)
                NSApp.terminate(nil)
                return
            }
            if TranscriptReviewProbe.output != nil {
                do { try await TranscriptReviewProbe.actions(front) }
                catch { DemoStorage.fail("Offscreen action probe failed: \(error)") }
            }
            view.layoutSubtreeIfNeeded()
            bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
            view.cacheDisplay(in: view.bounds, to: bitmap)
            do {
                guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
                try data.write(to: URL(fileURLWithPath: path))
                // This is also a runtime assertion that snapshot mode never became a live app.
                DemoStorage.require(model.services == nil && !NSApp.windows.contains { $0.isVisible }, "Snapshot activated live services or windows")
                DemoStorage.require(model.store?.folder == DemoStorage.data.appending(path: "state"), "Snapshot state store is not isolated")
                print("snapshot: offscreen, no services, no visible windows")
                print("snapshot: isolated storage \(DemoStorage.home.path), defaults \(DemoStorage.suite)")
                DemoStorage.cleanUp()
            } catch { print("snapshot: \(error)") }
            NSApp.terminate(nil)
        }
    }
    /// An opt-in capture of this process's fixture window validates native glass and switches.
    /// It retains snapshot storage isolation and never starts helpers or services.
    private static func renderNativeWindow(window: NSWindow, model: AppModel, path: String) {
        NSApp.setActivationPolicy(.regular)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(4))
            do {
                print("snapshot: visible=\(window.isVisible) key=\(window.isKeyWindow) active=\(NSApp.isActive)")
                DemoStorage.require(window.isVisible && (!window.canBecomeKey || window.isKeyWindow), "Native snapshot window is not active")
                DemoStorage.require(model.services == nil, "Native snapshot activated services")
                DemoStorage.require(model.store?.folder == DemoStorage.data.appending(path: "state"), "Snapshot store is not isolated")
                let content = try await SCShareableContent.currentProcess
                guard let ownWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                    DemoStorage.fail("Native snapshot window is missing")
                }
                let config = SCStreamConfiguration()
                config.width = Int(window.frame.width * 2)
                config.height = Int(window.frame.height * 2)
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: ownWindow), configuration: config)
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    DemoStorage.fail("Native snapshot PNG is missing")
                }
                try data.write(to: URL(fileURLWithPath: path))
                print("snapshot: current-process fixture window, no services, isolated storage")
                DemoStorage.cleanUp()
            } catch { DemoStorage.fail("Native snapshot failed: \(error)") }
            NSApp.terminate(nil)
        }
    }

    @ViewBuilder private static func snapshotContent(_ model: AppModel) -> some View {
        // A SwiftUI sheet cannot present from a hidden host; render its own content directly.
        if environment["OPERATOR_UI_REVIEW"] == "1", let run = model.history.dictations.first {
            TranscriptReviewView(history: model.history, run: run, scrollTo: scroll).kitAppearance()
        }
        else if let variant = environment["OPERATOR_UI_WEBSITE_PROMPT"] { WebsitePromptDemo.view(variant) }
        else if let word = environment["OPERATOR_UI_DICT_WORD"] {
            WordPopover(word: word, dictionary: model.dictionary,
                        choices: InstalledAppList.shared.choices(recent: model.history.dictations),
                        names: [:], renamed: { _ in }, close: {})
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Color.kitContent)
                .kitAppearance()
        }
        else if environment["OPERATOR_UI_OPENAI"] == "key" {
            OpenAIKeyView(model: model, setup: OpenAISetup(), select: {})
        }
        else if environment["OPERATOR_UI_OPENAI"] == "test" {
            ServerTestView(model: model, done: {}, openAI: OpenAISetup())
        }
        else if environment["OPERATOR_UI_SERVER_TEST"] != nil { ServerTestView(model: model, done: {}) }
        else if expands("calibration") { CalibrationSheet(model: model) }
        else if expands("trigger-editor") { TriggerEditor(model: model) }
        else { OperatorWindow(model: model) }
    }
    /// A quiet synthetic tone, not recorded speech or model output. Only demo storage is used.
    private static func syntheticRecording(_ archive: TranscriptArchive, id: String) {
        let count = 192000
        var data = Data()
        func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(count * 2 + 36)); ascii("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(16000); u32(32000); u16(2); u16(16); ascii("data"); u32(UInt32(count * 2))
        for index in 0..<count {
            let sample = Int16(1200 * sin(Double(index) * 2 * .pi * 220 / 16000))
            u16(UInt16(bitPattern: sample))
        }
        do {
            let folder = archive.recordingFolder(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = folder.appendingPathComponent("audio.wav")
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { DemoStorage.fail("Synthetic recording fixture failed: \(error)") }
    }
    private static var attached = false
    static var search: String? { environment["OPERATOR_UI_SEARCH"] }
    static var scroll: String? { environment["OPERATOR_UI_SCROLL"] }
    static func expands(_ name: String) -> Bool {
        guard let value = environment["OPERATOR_UI_EXPAND"] else { return false }
        return value == "1" || value.split(separator: ",").contains(Substring(name))
    }

    /// A channel that accepts every request and answers none.
    final class Channel: HelperChannel {
        func send(_ engine: HelperEngine, line: String) throws {}
        func restart(_ engine: HelperEngine) {}
        func retry(_ engine: HelperEngine) throws {}
    }

    static func makeModel() -> AppModel {
        let store = StateStore(folder: DemoStorage.data.appending(path: "state"))
        let empty = environment["OPERATOR_UI_EMPTY"] == "1"
        var settings = OperatorSettings()
        if environment["OPERATOR_UI_CLEANUP_ENGINE"] == "off" { settings.cleanupEnabled = false }
        if environment["OPERATOR_UI_LANGUAGE"] == "en" { settings.language = .english }
        if environment["OPERATOR_UI_VOICE_COMMANDS"] == "off" { settings.voiceCommands = false }
        if environment["OPERATOR_UI_ABBREVIATE_UNITS"] == "off" { settings.abbreviateUnits = false }
        if environment["OPERATOR_UI_PROFANITY_FILTER"] == "on" { settings.profanityFilter = true }
        if environment["OPERATOR_UI_SPOKEN_PUNCTUATION"] == "off" { settings.spokenPunctuation = false }
        if environment["OPERATOR_UI_LEARN_CORRECTIONS"] == "on" { settings.learnFromCorrections = true }
        settings.onboarded = environment["OPERATOR_UI_SETUP"] != "1"
        settings.microphone = ""
        if environment["OPERATOR_UI_SERVER"] == "1" {
            settings.server.enabled = true
            settings.server.address = "192.0.2.7:12330"
            settings.server.token = "demo"
        }
        if environment["OPERATOR_UI_OPENAI"] != nil {
            settings.server.enabled = true
            settings.server.provider = .openAI
        }
        settings.screenContext = environment["OPERATOR_UI_SCREEN_CONTEXT"] != nil
        var fixtureRuns = empty ? [] : runs()
        if environment["OPERATOR_UI_REVIEW"] == "1" {
            var run = Run(id: "review-fixture", text: "Send Nick the report. Use 100% of the 3 TB drive.", mode: .dictation,
                          model: "cohere-transcribe", seconds: 0.48, duration: 12, created: "2026-11-04T10:00:00Z", appName: "Mail")
            run.cleanup = .object(["seconds": .double(1.24), "stopSeconds": .double(0.18), "layout": .object(["seconds": .double(0.31), "stopSeconds": .double(0.08)])])
            run.extra = ["workerRequestSeconds": .double(0.48), "workerStopSeconds": .double(0.62), "sampleCount": .int(192000), "reviewVersion": .int(1), "recognition": .string("send nick the report use one hundred percent of the three terabytes drive"),
                         "recognitionSource": .string("Live sentences after loop suppression and stitching; exact model calls are in stage evidence")]
            fixtureRuns = [run]
            if environment["OPERATOR_UI_REVIEW_PROBE"] != nil {
                fixtureRuns.insert(Run(id: "different-row", text: "This row must not open the requested review.", created: "2026-11-04T11:00:00Z"), at: 0)
            }
        }
        let history = TranscriptHistory(store: store, runs: fixtureRuns)
        if environment["OPERATOR_UI_REVIEW"] == "1", let archive = history.archive {
            syntheticRecording(archive, id: "review-fixture")
            if environment["OPERATOR_UI_REVIEW_PROBE"] != nil {
                try? archive.save(Run(id: "archive-only", text: "An older archived transcription.", created: "2025-01-01T10:00:00Z"))
            }
            try? archive.append(.init(fields: .object(["stage": .string("recognition"), "kind": .string("model"), "status": .string("completed"),
                "model": .string("cohere-transcribe"), "output": .string("send nick the report use one hundred percent of the three terabytes drive") ])), run: "review-fixture")
            try? archive.append(.init(fields: .object(["stage": .string("qwenRewrite"), "kind": .string("model"), "status": .string("completed"),
                "input": .string("send Nick the report use one hundred percent of the three terabytes drive"),
                "output": .string("Send Nick the report. Use one hundred percent of the three terabytes drive.")])), run: "review-fixture")
        }
        if environment["OPERATOR_UI_REVIEW_HISTORY"] == "1", let archive = history.archive {
            try? archive.correct("review-fixture", stage: .recognition, target: "Send Nick the report. Use 100% of the 3 TB drive.", approvedUnchanged: false)
            try? archive.correct("review-fixture", stage: .formatting, target: "Send Nick the report. Use 100% of the 3 TB drive.", approvedUnchanged: true,
                                 input: "Send Nick the report. Use 100% of the 3 TB drive.", inputSource: "fixture recognition correction")
            try? archive.markFault("review-fixture", source: .both)
        }
        // Recognition fixed, formatting not reviewed yet: formatting follows the fixed recognition.
        if environment["OPERATOR_UI_REVIEW_FAULT"] == "formatting", let archive = history.archive {
            try? archive.markFault("review-fixture", source: .formatting)
        }
        if environment["OPERATOR_UI_REVIEW_FAULT"] == "1", let archive = history.archive {
            try? archive.markFault("review-fixture", source: .recognition)
            try? archive.correct("review-fixture", stage: .recognition, target: "send Nick the report use 100% of the 3 TB drive", approvedUnchanged: false)
        }
        // Graded rows: the first is correct, the second needs changes.
        if environment["OPERATOR_UI_GRADES"] == "1", let archive = history.archive {
            let ids = history.dictations.prefix(2).map(\.id)
            if let first = ids.first { try? archive.markFault(first, source: .neither) }
            if ids.count > 1 { try? archive.markFault(ids[1], source: .formatting) }
        }
        if environment["OPERATOR_UI_DICT_SUGGESTIONS"] == "1", let archive = history.archive {
            for (index, pair) in [("Open Design Kit", "Open DesignKit"), ("Use design kit", "Use DesignKit"),
                                  ("Start Orbet dev server", "Start Orbit dev server"),
                                  ("Run orbet dev server", "Run Orbit dev server")].enumerated() {
                var run = Run(id: "spelling-\(index)", text: pair.0, mode: .dictation,
                              appId: "com.apple.Terminal", appName: "Terminal")
                run.extra["recognition"] = .string(pair.0)
                do {
                    try archive.save(run)
                    try archive.markFault(run.id, source: .recognition)
                    try archive.correct(run.id, stage: .recognition, target: pair.1, approvedUnchanged: false,
                                        spellingReview: archive.detail(run.id)?.faults.last?.id)
                } catch { DemoStorage.fail("Could not prepare spelling corrections") }
            }
            // A word the dictionary lacks, corrected after pasting.
            for index in 0..<2 {
                let run = Run(id: "observed-\(index)", text: "Ask Hauser about it", mode: .dictation,
                              appId: "com.apple.Terminal", appName: "Terminal")
                do {
                    try archive.save(run)
                    try archive.recordObservedEdit(runId: run.id, pasted: "Hauser", edited: "Hauzer", app: nil)
                } catch { DemoStorage.fail("Could not prepare observed corrections") }
            }
        }
        history.refreshFaults()
        let dictionary = DictionaryModel(store: store, state: empty ? DictionaryState() : dictionaryState())
        let memory: UInt64 = (environment["OPERATOR_UI_MEMORY"].flatMap { UInt64($0) } ?? 64) << 30
        let coordinator = DictationCoordinator(channel: Channel(), keys: Keys(), runs: history, words: dictionary,
                                               settings: DictationSettings(settings, dictionaryEnabled: dictionary.enabled, memoryBytes: memory))
        let model = AppModel(settings: settings, history: history, dictionary: dictionary, coordinator: coordinator,
                             store: store, memoryBytes: memory)
        CommandsDemo.attach(model, empty: empty)
        model.localAPI = LocalAPIStatus(url: "http://127.0.0.1:12321", port: 12321, defaultPort: 12321, enabled: true, error: nil)
        model.loginItem = .enabled
        model.websites = ApiWebsitesModel(settings: Websites())
        model.websites?.refresh()
        return model
    }

    /// Puts the coordinator and the page in the requested state.
    static func configure(_ model: AppModel) {
        guard enabled else { return }
        if let appearance = environment["OPERATOR_UI_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
        }
        if environment["OPERATOR_UI_SETUP"] == "0" { model.setupOpen = false }
        if environment["OPERATOR_UI_SETUP"] == "1" { model.setupOpen = true }
        if let screen = environment["OPERATOR_UI_SCREEN"], let page = Page(rawValue: screen) { model.page = page }
        let c = model.coordinator
        func emit(_ type: String, _ engine: HelperEngine = .speech, _ fields: [String: HelperJSON] = [:]) {
            c.handle(HelperEvent(type, engine: engine, fields))
        }
        c.launch()
        emit("microphones", .native, ["devices": [["uid": "built-in", "name": "MacBook Pro Microphone", "bluetooth": false],
                                                  ["uid": "studio", "name": "Studio Display Microphone", "bluetooth": false],
                                                  ["uid": "pods", "name": "AirPods Pro", "bluetooth": true]],
                                      "defaultUid": "built-in"])
        emit("permissions", .native, ["microphone": .bool(environment["OPERATOR_UI_NOTICE"] != "microphone"),
                                      "screenCapture": .bool(environment["OPERATOR_UI_SCREEN_CONTEXT"] == "2")])
        if environment["OPERATOR_UI_SCREEN_CONTEXT"] != nil { c.showScreenContext(screenContext) }
        model.permissionsKnown = true
        model.keyboardChanged(KeyboardStatus(accessibility: environment["OPERATOR_UI_NOTICE"] != "keyboard", inputMonitoring: false,
                                             hotkey: environment["OPERATOR_UI_NOTICE"] != "keyboard", secureInput: false))
        let loaded: [String: HelperJSON] = ["model": "cohere-transcribe", "detector": .string(c.settings.languageDetector), "seconds": 3]
        switch environment["OPERATOR_UI_STATUS"] {
        case "loading":
            emit("progress", .speech, ["message": "Loading the speech model…"])
        case "downloading":
            emit("progress", .speech, ["message": "Downloading the speech model. This happens once.", "percent": 42])
        case "cleanup":
            emit("loaded", .speech, loaded)
            emit("cleanupProgress", .speech, ["model": "qwen35-4b", "message": "Downloading Qwen3.5 4B. This happens once.", "percent": 67])
        case "recording":
            emit("loaded", .speech, loaded)
            emit("cleanupLoaded", .speech, ["model": .string(c.settings.postProcessing)])
            _ = c.control(.start)
            emit("recording", .native, ["inputDevice": ["name": "MacBook Pro Microphone", "bluetooth": false, "fellBack": false]])
        default:
            emit("loaded", .speech, loaded)
            emit("cleanupLoaded", .speech, ["model": .string(c.settings.postProcessing)])
        }
        switch environment["OPERATOR_UI_NOTICE"] {
        case "worker":
            emit("workerFailed", .speech, ["message": "The speech engine keeps stopping. Retry, or restart Operator."])
        case "model":
            emit("error", .speech, ["message": "The speech model could not be downloaded: the network is offline. Check the connection and retry."])
        default: break
        }
        if environment["OPERATOR_UI_SERVER"] == "1" {
            emit("serverStatus", .speech, ["state": "ready", "name": "gpuhost", "latency": 9.4])

        }
        SetupDemo.configure(model)
        ServerDemo.configure(model)
    }

    static func attach(window: NSWindow) {
        guard enabled, !snapshotting, !attached else { return }
        attached = true
        if let size = environment["OPERATOR_UI_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            window.setContentSize(NSSize(width: size[0], height: size[1]))
        }
        window.center()
        // Explicit live demos only; offscreen snapshots never attach this window.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        TranscriptReviewProbe.startLifecycle()
        if environment["OPERATOR_UI_TEST_CLOSE"] == "1" {
            Task {
                try? await Task.sleep(for: .seconds(1))
                window.performClose(nil)
                try? await Task.sleep(for: .seconds(0.5))
                print("close test: window \(NSApp.windows.contains(window) ? "exists" : "gone"), visible \(window.isVisible)")
                AppModel.shared.showWindow()
                try? await Task.sleep(for: .seconds(0.5))
                print("reopen test: visible \(window.isVisible), page \(AppModel.shared.page.rawValue)")
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
    }

    /// Settings → Local API: two allowed entries and four websites that asked.
    final class Websites: WebsiteSettings {
        func overview() -> WebsiteOverview {
            let now = WebsiteActivityLog.nowMilliseconds()
            let allowed = ["*.test", "http://annotator.test:5173"].compactMap { try? OriginEntry.parse($0).get() }
            return WebsiteOverview(allowed: allowed.map { .init(entry: $0.description, detail: $0.detail) }, ask: true, activity: [
                WebsiteActivity(origin: "http://annotator.test:5173", last: now - 20_000, count: 14, outcome: .allowed, action: "start dictation"),
                WebsiteActivity(origin: "https://dashboard.test", last: now - 4 * 60_000, count: 3, outcome: .allowed, action: "read the dictation status"),
                WebsiteActivity(origin: "https://tracker.example", last: now - 12 * 60_000, count: 2, outcome: .denied, action: "start dictation"),
                WebsiteActivity(origin: "http://localhost:3000", last: now - 31 * 60_000, count: 1, outcome: .blocked, action: "stop dictation"),
            ])
        }
        func add(_ text: String) throws(ControlError) -> String { text }
        func remove(_ entry: String) throws(ControlError) {}
        func setAsk(_ ask: Bool) throws(ControlError) {}
    }

    /// What the speech worker reports for a dictation into a terminal with screen context on.
    private static let screenContext: HelperJSON = [
        "tokens": 9, "promptTokens": 38, "reason": "included", "source": "Screenshot OCR, nearest to caret",
        "capturedText": "dev@macbook ~/apps/operator/mac\n$ swift test --package-path app/Core\nBuilding for debugging...\n✔ Suite ApiWebsitesTests passed\n✔ Suite OriginGateTests passed\n$ git log --oneline -3\nbc469a1 Transcript rows: allow for the app artwork's inset\nc45974b Settings: one file per group",
        "text": "ApiWebsitesTests OriginGateTests nckrtl swift-test",
        "prompt": "Operator, Orbit, Vault, DesignKit, Sanne, Pieter, WireGuard, Cohere, MLX, Qwen. ApiWebsitesTests OriginGateTests nckrtl swift-test",
    ]

    @MainActor final class Keys: PasteKeySending {
        func sendPaste() throws {}
        func sendReturn() throws {}
    }

    // MARK: Made-up data

    /// Dictations over the last days, in apps that are on most Macs.
    private static func runs() -> [Run] {
        let now = Date()
        let calendar = Calendar.current
        func at(_ days: Int, _ hour: Int, _ minute: Int) -> String {
            let day = calendar.date(byAdding: .day, value: -days, to: now)!
            let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.string(from: min(date, now.addingTimeInterval(-60)))
        }
        func run(_ id: Int, _ text: String, _ app: (String, String)?, _ created: String, language: String = "en",
                 place: String? = nil, notPasted: Bool = false, duration: Double = 6.4, seconds: Double = 0.38) -> Run {
            Run(id: "demo-\(id)", text: text, mode: .dictation, model: "cohere-transcribe", seconds: seconds, duration: duration,
                language: language, created: created, appId: app?.0, appName: app?.1, place: place,
                delivery: notPasted ? .notPasted : .pasted)
        }
        let mail = ("com.apple.mail", "Mail"), safari = ("com.apple.Safari", "Safari"), notes = ("com.apple.Notes", "Notes")
        let messages = ("com.apple.MobileSMS", "Messages"), terminal = ("com.apple.Terminal", "Terminal")
        let reminders = ("com.apple.reminders", "Reminders")
        let today = calendar.component(.hour, from: now)
        let h = max(9, min(today, 22))
        var fixtures = [
            run(1, "Can you send me the notes from this morning's call? I want to go through the open questions before Thursday.", messages, at(0, h, 2), duration: 5.1, seconds: 0.31),
            run(2, "Refactor the status card so it only shows while the models download or load, and move the permission prompts to a notice at the top of the page.", terminal, at(0, h - 1, 47), duration: 9.8, seconds: 0.52),
            run(3, "Hoi Sanne, de offerte staat klaar. Ik stuur hem morgenochtend door zodra Pieter de laatste cijfers heeft bevestigd.", mail, at(0, h - 2, 15), language: "nl", duration: 8.2, seconds: 0.47),
            run(4, "Book a table for four at 7:30 on Friday, somewhere near the station.", safari, at(0, h - 3, 31), place: "OpenTable — Restaurants near Amsterdam Centraal", notPasted: true, duration: 4.0, seconds: 0.29),
            run(5, "Ideas for the offsite: a short walk in the morning, then two working sessions, and dinner at the place by the river.", notes, at(1, 16, 8), duration: 7.3, seconds: 0.41),
            run(6, "Thanks for the quick review. I fixed the two edge cases you found and added tests for both.", safari, at(1, 11, 42), place: "Pull request #482 · nckrtl/operator", duration: 5.6, seconds: 0.35),
            run(7, "Buy oat milk, coffee beans and batteries for the keyboard.", reminders, at(3, 9, 12), duration: 3.2, seconds: 0.22),
            run(8, "Gracias por la invitación, nos vemos el sábado.", messages, at(3, 8, 55), language: "es", duration: 2.9, seconds: 0.24),
            run(9, "Draft: the Dictionary keeps the names you use, and Qwen decides from the sentence whether you meant one of them.", nil, at(9, 14, 20), duration: 7.9, seconds: 0.44),
        ]
        if environment["OPERATOR_UI_ANNOTATOR_ICON"] == "1" {
            fixtures[0].appId = "com.nckrtl.annotator"
            fixtures[0].appName = "Annotator"
            fixtures[1].appId = "com.nckrtl.annotator.native"
            fixtures[1].appName = "AnnotatorNative"
            fixtures[2].appId = nil
            fixtures[2].appName = "Annotator"
        }
        if environment["OPERATOR_UI_LONG_TRANSCRIPT"] == "1" {
            fixtures[0].text = "First line of the transcription.\nSecond line of the transcription.\nThird line of the transcription.\nFourth line of the transcription.\nFifth line of the transcription.\nSixth line stays in the full text.\nSeventh line is copied as well."
        }
        return (0..<fixtureCopies).flatMap { copy in
            fixtures.map { fixture in
                var run = fixture
                run.id += "-copy-\(copy)"
                return run
            }
        }
    }

    static var fixtureCopies: Int {
        min(100, max(1, environment["OPERATOR_UI_FIXTURE_COPIES"].flatMap(Int.init) ?? 1))
    }

    /// Words for every app, and words limited to one or more apps (Anouk to four: two icons and "+2").
    private static func dictionaryState() -> DictionaryState {
        let mail = "com.apple.mail", messages = "com.apple.MobileSMS", safari = "com.apple.Safari"
        let terminal = "com.apple.Terminal", notes = "com.apple.Notes"
        let words = ["Operator", "Orbit", "Vault", "DesignKit", "Sanne", "Pieter", "Anouk", "WireGuard", "pgbouncer", "Cohere",
                     "MLX", "Qwen", "OpenTable", "Tauri"]
        var state = DictionaryState(words: words.joined(separator: "\n"),
                               apps: DictionaryApps(names: [mail: "Mail", messages: "Messages", safari: "Safari", terminal: "Terminal", notes: "Notes"],
                                                    words: ["sanne": [mail, messages], "pieter": [mail], "anouk": [messages, mail, notes, safari],
                                                            "wireguard": [terminal, safari], "pgbouncer": [terminal], "opentable": [safari],
                                                            "tauri": [terminal]]))
        state.details = ["orbit": DictionaryDetail(note: "Our server fleet manager, e.g. \"Deploy it with Orbit.\"", soundsLike: ["orbit", "or bit"]),
                         "tauri": DictionaryDetail(note: "", soundsLike: ["tori", "towery"])]
        return state
    }
}
private final class NativeSnapshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
#endif
