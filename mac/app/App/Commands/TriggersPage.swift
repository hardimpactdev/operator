import SwiftUI
import DesignKit
import OperatorCommands

struct TriggersPage: View {
    @Bindable var model: AppModel
    @State private var adding = false
    @State private var calibrating = false
    @State private var inventoryOpen = false
    @State private var phrasesOpen = false
    @State private var query = ""

    var body: some View {
        let inventory = model.commands.inventoryModel
        GroupsPage(title: "Triggers", notices: model.notices) {
            KitToolbarGroup { KitToolbarButton(icon: .plus, help: "Add trigger") { adding = true } }
        } content: {
            if let error = model.commands.triggers.saveError { KitGroup { KitNotice(error, tone: .error) } }
            KitGroup("Your triggers", footer: "Your own names for links, apps and rooms. They work right away in commands.") {
                if model.commands.triggers.items.isEmpty {
                    KitRow("No triggers yet") { Button("Add trigger") { adding = true }.buttonStyle(.kit) }
                }
                ForEach(model.commands.triggers.items) { trigger in
                    KitRow(trigger.name, detail: ([inventory.describe(trigger.action)] + trigger.phrases).joined(separator: " · ")) {
                        KitIconButton(.trash, help: "Delete \(trigger.name)") { model.commands.triggers.delete(id: trigger.id) }
                    }
                }
            }
            KitGroup("Calibration", footer: "Say an app or room name ten times after the beep. Operator learns its sound. Another round adds ten more takes.") {
                KitRow("Calibrate a command", detail: "Help Operator recognize the way you say a name.") {
                    Button("Calibrate…") { calibrating = true }.buttonStyle(.kit).disabled(model.coordinator.isBusy)
                }
            }
            KitGroup {
                KitRow("Apps, rooms and displays", detail: inventory.summary) {
                    Button(inventory.syncing ? "Syncing…" : "Sync now") { Task { await inventory.load(refresh: true) } }
                        .buttonStyle(.kit).disabled(inventory.syncing)
                }
                KitDisclosure("Inventory", isExpanded: $inventoryOpen) {
                    VStack(alignment: .leading, spacing: Kit.Space.s) {
                        ForEach(inventory.rooms, id: \.slug) { room in Text("\(room.name) · Room").font(.kitBody) }
                        ForEach(inventory.inventory?.displays ?? []) { display in Text("\(display.name) · Display").font(.kitBody) }
                        ForEach(inventory.apps) { app in Text(app.name).font(.kitBody) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            KitGroup {
                KitDisclosure("What you can say", isExpanded: $phrasesOpen) {
                    KitSearchField(text: $query, prompt: "Find a command")
                    ForEach(Array(inventory.phrases(triggers: model.commands.triggers.items, saved: model.commands.saved.items)
                        .filter { $0.matches(query) }.enumerated()), id: \.offset) { _, phrase in
                        VStack(alignment: .leading, spacing: Kit.Space.xs) {
                            Text(phrase.say).font(.kitBody)
                            Text(phrase.does).font(.kitDetail).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, Kit.Space.xs)
                    }
                }
            }
        }
        .task { await inventory.load() }
        .sheet(isPresented: $adding) { TriggerEditor(model: model) }
        .sheet(isPresented: $calibrating) { CalibrationSheet(model: model) }
        #if DEBUG
        .onAppear {
            if !MacDemo.snapshotting, MacDemo.expands("trigger-editor") { adding = true }
            if !MacDemo.snapshotting, MacDemo.expands("calibration") { calibrating = true }
            phrasesOpen = MacDemo.expands("phrases")
        }
        #endif
    }
}

struct TriggerEditor: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var phrases = ""
    @State private var kind = "link"
    @State private var target = ""
    @State private var error: String?

    var body: some View {
        KitSheet("Add trigger") {
            if let error { KitGroup { KitNotice(error, tone: .error) } }
            KitGroup {
                KitInputRow("Name", text: $name, prompt: "Project notes", focusOnAppear: true)
                KitInputRow("Extra phrases", text: $phrases, prompt: "Notes, my project")
                KitLabeledRow("Action") {
                    KitPicker(selection: $kind, options: [("link", "Open link"), ("app", "Open app"), ("room", "Switch room")])
                }
                if kind == "link" { KitInputRow("Link", text: $target, prompt: "https://… or an app link") }
                else { CommandTargetRow(model: model, kind: kind, target: $target) }
            }
            Text("Separate extra phrases with commas. Each name or phrase must be unique.").font(.kitDetail).foregroundStyle(.secondary)
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.kitSecondary).keyboardShortcut(.cancelAction)
            Button("Add") {
                do {
                    let action: TriggerAction = kind == "app" ? .app(appId: target) : kind == "room" ? .room(slug: target) : .link(url: target)
                    try model.commands.triggers.add(name: name, phrases: phrases, action: action)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }.buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .frame(width: 560, height: 350)
        .onChange(of: kind) { target = "" }
    }
}

struct CommandTargetRow: View {
    let model: AppModel
    let kind: String
    @Binding var target: String
    var body: some View {
        KitLabeledRow(kind == "room" ? "Room" : "App") {
            KitPicker(selection: $target, options: [("", "Choose…")] + (kind == "room"
                ? model.commands.inventoryModel.rooms.map { ($0.slug, $0.name) }
                : model.commands.inventoryModel.apps.map { ($0.id, $0.name) }))
        }
    }
}

struct CalibrationSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind = "app"
    @State private var target = ""
    @State private var session: CalibrationSession?
    @State private var message: String?

    var body: some View {
        KitSheet("Calibrate a command") {
            if let session {
                KitGroup {
                    KitRow(session.name) { Text("\(session.heard.count) / \(session.takes)").font(.kitDetail).foregroundStyle(.secondary) }
                    KitRow(session.prompt) { if session.recording { KitStatusIcon(.working, label: "Recording") } }
                }
                if let error = session.error { KitGroup { KitNotice(error, tone: .error) } }
                if let message { Text(message).font(.kitDetail).foregroundStyle(.secondary) }
            } else {
                KitGroup {
                    KitLabeledRow("Type") {
                        KitPicker(selection: $kind, options: [("app", "App"), ("room", "Room")])
                    }
                    CommandTargetRow(model: model, kind: kind, target: $target)
                }
            }
            Text("Say the name after each beep. Ten short recordings teach Operator its sound. Takes stay on this Mac and never paste or run a command.")
                .font(.kitDetail).foregroundStyle(.secondary)
        } actions: {
            Button(session?.finishTitle ?? "Cancel") { _ = session?.finish(); dismiss() }
                .buttonStyle(.kitSecondary).keyboardShortcut(.cancelAction)
            if session?.recording == true {
                Button("Pause") { session?.pause() }.buttonStyle(.kitPrimary)
            } else if session?.isComplete != true {
                Button(session?.startTitle ?? "Start") { start() }.buttonStyle(.kitPrimary)
                    .disabled(session == nil && target.isEmpty)
            }
        }
        .frame(width: 520, height: 350)
        .task { await model.commands.inventoryModel.load() }
        .onChange(of: kind) { target = "" }
        .onDisappear { _ = session?.finish() }
    }

    private func start() {
        if session == nil {
            let action: TriggerAction = kind == "room" ? .room(slug: target) : .app(appId: target)
            let name = kind == "room" ? model.commands.inventoryModel.roomName(target) : model.commands.inventoryModel.appName(target)
            session = model.commands.calibration(for: action, name: name)
        }
        Task { message = await session?.run() }
    }
}
