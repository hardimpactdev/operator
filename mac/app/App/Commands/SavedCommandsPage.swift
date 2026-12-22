import SwiftUI
import DesignKit
import OperatorCommands

struct SavedCommandsPage: View {
    @Bindable var model: AppModel
    @State private var request = ""
    @State private var preview: CommandRun?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        GroupsPage(title: "Saved commands", notices: model.notices) { EmptyView() } content: {
            if let error = error ?? model.commands.saved.saveError { KitGroup { KitNotice(error, tone: .error) } }
            KitGroup("Try a command", footer: "Preview the steps before running them. “This app” means the app used for your last recording.") {
                KitInputRow("Command", text: $request, prompt: "Open Safari and move it left") {
                    Button("Preview", action: inspect).buttonStyle(.kit)
                        .disabled(working || !model.coordinator.status.isArmable || request.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if working {
                    KitRow("Checking the command…") {
                        Button("Cancel") { model.commands.cancelPreview(); working = false }.buttonStyle(.kit)
                    }
                }
                if let preview {
                    if let plan = preview.plan { CommandPlanList(plan: plan, model: model) }
                    KitRow(preview.message) {
                        if preview.plan != nil {
                            Button("Run") {
                                Task {
                                    do { try await model.commands.runPreview(preview); model.page = .commands }
                                    catch { self.error = error.localizedDescription }
                                }
                            }.buttonStyle(.kit).disabled(!model.coordinator.status.isArmable)
                        }
                    }
                }
            }
            if model.commands.saved.items.isEmpty {
                Text("Save a finished command from Commands, then say its name to run it again.")
                    .font(.kitDetail).foregroundStyle(.secondary).padding(.horizontal, Kit.rowInset)
            }
            ForEach(model.commands.saved.items) { item in
                SavedCommandCard(model: model, item: item)
            }
        }
        .task { await model.commands.inventoryModel.load() }
        .onChange(of: request) { model.commands.cancelPreview(); preview = nil; working = false }
        .onDisappear { model.commands.cancelPreview() }
    }

    private func inspect() {
        working = true; error = nil; preview = nil
        Task {
            preview = await model.commands.preview(request, context: model.commands.lastContext)
            working = false
        }
    }
}

struct CommandPlanList: View {
    let plan: Plan
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.s) {
            ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(StepView.describe(step, appName: model.commands.inventoryModel.appName))")
                    .font(.kitBody).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(Kit.rowInset)
    }
}

private struct SavedCommandCard: View {
    let model: AppModel
    let item: SavedCommand
    @State private var editing = false
    @State private var deleting = false
    @State private var error: String?
    @State private var values: [String: String] = [:]

    var body: some View {
        KitGroup {
            KitRow(item.title, detail: item.stateText) {
                KitSwitch("Use \(item.title)", isOn: Binding(get: { item.enabled }, set: { enabled in
                    attempt { try model.commands.saved.setEnabled(id: item.id, enabled) }
                }))
            }
            CommandPlanList(plan: item.plan, model: model)
            ForEach(item.parameters, id: \.name) { parameter in
                KitInputRow(parameter.name, text: Binding(get: { values[parameter.name] ?? "" }, set: { values[parameter.name] = $0 }),
                            prompt: parameter.kind.rawValue.capitalized)
            }
            if let error { Text(error).font(.kitDetail).foregroundStyle(Color.kitErrorText).padding(Kit.rowInset) }
            KitRow("Say “\(item.title)”") {
                HStack(spacing: Kit.Space.s) {
                    Button("Run") {
                        Task {
                            do { try await model.commands.run(item, values: values, context: model.commands.lastContext); model.page = .commands }
                            catch { self.error = error.localizedDescription }
                        }
                    }.buttonStyle(.kit).disabled(!model.coordinator.status.isArmable)
                    Menu { options } label: { KitIconImage(.more, size: 13) }.menuStyle(.borderlessButton).fixedSize()
                }
            }
        }
        .contextMenu { options }
        .sheet(isPresented: $editing) { SavedCommandEditor(model: model, item: item) }
        .confirmationDialog("Delete “\(item.title)”?", isPresented: $deleting) {
            Button("Delete", role: .destructive) { model.commands.saved.delete(id: item.id) }
        }
    }

    @ViewBuilder private var options: some View {
        Button("Edit…") { editing = true }
        Button("Mark wrong") { model.commands.saved.markWrong(id: item.id) }
        Button("Use fixed steps") { attempt { try model.commands.saved.useFixedSteps(id: item.id) } }
        Button("Delete…", role: .destructive) { deleting = true }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work(); error = nil } catch { self.error = error.localizedDescription }
    }
}

private struct SavedCommandEditor: View {
    let model: AppModel
    let item: SavedCommand
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var plan: String
    @State private var parameters: String
    @State private var error: String?

    init(model: AppModel, item: SavedCommand) {
        self.model = model; self.item = item
        _title = State(initialValue: item.title)
        let text = SavedCommandsModel.editorText(item)
        _plan = State(initialValue: text.plan); _parameters = State(initialValue: text.parameters)
    }

    var body: some View {
        KitSheet("Edit saved command") {
            if let error = error ?? model.commands.saved.saveError { KitGroup { KitNotice(error, tone: .error) } }
            KitGroup { KitInputRow("Name", text: $title) }
            KitGroup("Steps", footer: "Changing steps or parameters requires a successful run before voice reuse.") {
                KitInputRow("Plan", text: $plan, mono: true, lines: 8...20, showsLabel: false)
            }
            KitGroup("Parameters") { KitInputRow("Parameters", text: $parameters, mono: true, lines: 3...8, showsLabel: false) }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.kitSecondary).keyboardShortcut(.cancelAction)
            Button("Save") {
                do {
                    try model.commands.saved.edit(id: item.id, title: title, planJSON: plan, parametersJSON: parameters)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }.buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
        }.frame(width: 560, height: 640)
    }
}
