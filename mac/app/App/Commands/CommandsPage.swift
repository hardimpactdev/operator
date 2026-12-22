import SwiftUI
import DesignKit
import OperatorCore
import OperatorCommands

struct CommandsPage: View {
    @Bindable var model: AppModel
    @State private var clear = false

    var body: some View {
        CommandFeed(model: model)
            .kitTopBar {
                PageBar(title: "Commands") {
                    KitToolbarGroup {
                        KitToolbarMenu(icon: .more, help: "Command history") {
                            Button("Clear history…", role: .destructive) { clear = true }
                                .disabled(model.commands.history.runs.isEmpty)
                        }
                    }
                }
            }
            .confirmationDialog("Clear command history?", isPresented: $clear) {
                Button("Clear history", role: .destructive) { model.commands.history.clear() }
            } message: { Text("Saved commands and transcriptions stay.") }
            .task { await model.commands.inventoryModel.load() }
    }
}

/// Shared by the main page and the menu-bar panel. Diagnostics are built only when opened.
struct CommandFeed: View {
    @Bindable var model: AppModel
    var compact = false
    var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let runs = model.commands.history.runs.filter { run in
            search.isEmpty || [run.request, run.message, run.correction ?? "", run.status.label]
                .contains { $0.localizedStandardContains(search) }
        }
        KitScrollView {
            LazyVStack(alignment: .leading, spacing: compact ? 0 : Kit.Space.m) {
                if let error = model.commands.history.saveError {
                    KitGroup { KitNotice(error, tone: .error) }
                        .padding(.horizontal, compact ? Kit.columnMargin : 0)
                }
                if model.commands.history.runs.isEmpty {
                    VStack(spacing: Kit.Space.s) {
                        Text("No commands yet").font(.kitLabel).foregroundStyle(.secondary)
                        Text("Press right ⌥ + right ⌘ together and say what to do.")
                            .font(.kitDetail).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.horizontal, compact ? Kit.columnContent : 0).padding(.vertical, 60)
                }
                if !model.commands.history.runs.isEmpty, runs.isEmpty {
                    Text("No commands match “\(search)”.")
                        .font(.kitLabel).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.horizontal, compact ? Kit.columnContent : 0).padding(.vertical, 60)
                }
                ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                    if !compact, index == 0 || Transcripts.dayLabel(run.created) != Transcripts.dayLabel(runs[index - 1].created) {
                        Text(Transcripts.dayLabel(run.created)).font(.kitSection).foregroundStyle(.secondary)
                            .padding(.horizontal, Kit.rowInset)
                    }
                    CommandCard(model: model, run: run, compact: compact)
                        .panelCaptureBounds("command-\(index)")
                    if compact, index < runs.count - 1 {
                        Rectangle().fill(Color.kitSeparator).frame(height: 0.5)
                    }
                }
            }
            .frame(maxWidth: Kit.readableWidth)
            .padding(.horizontal, compact ? 0 : Kit.columnMargin)
            .padding(.top, compact ? 0 : Kit.columnMargin)
            .padding(.bottom, Kit.columnMargin)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .kitBottomFade(height: compact ? 0 : 28)
    }
}

private struct CommandCard: View {
    @Bindable var model: AppModel
    let run: CommandRun
    var compact: Bool
    @State private var expanded = false
    @State private var diagnostics = false
    @State private var saving = false
    @State private var title = ""
    @State private var error: String?
    @State private var calibrating = false
    @State private var hovering = false

    var body: some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 0) { cardContent }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(hovering ? Color.kitHover : .clear)
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
            } else {
                KitGroup { cardContent }
            }
        }
        .contextMenu { options }
        .sheet(isPresented: $saving) {
            KitSheet("Save command") {
                KitGroup { KitInputRow("Name", text: $title, focusOnAppear: true) }
                Text("Say this name to run the same steps again.").font(.kitDetail).foregroundStyle(.secondary)
                if let error { KitGroup { KitNotice(error, tone: .error) } }
            } actions: {
                Button("Cancel") { saving = false }.buttonStyle(.kitSecondary).keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try model.commands.saveCommand(from: run, title: title); error = nil; saving = false }
                    catch { self.error = error.localizedDescription }
                }.buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
            }.frame(width: 480, height: 260)
        }
        .sheet(isPresented: $calibrating) { CalibrationSheet(model: model) }
        .onAppear {
            #if DEBUG
            expanded = MacDemo.expands("steps")
            diagnostics = MacDemo.expands("diagnostics")
            #endif
        }
    }

    private var stepTitle: String {
        let count = StepView.visibleSteps(run).count
        return "\(count) step\(count == 1 ? "" : "s")"
    }

    @ViewBuilder private var options: some View {
        Button("Save command…") { title = run.request; saving = true }
            .disabled(run.status != .completed || run.correction != nil)
        Button("Calibrate…") { calibrating = true }
        Button("Copy diagnostic log") { model.copy(model.commands.history.diagnostic(run)) }
        Button("Mark wrong") { model.commands.markWrong(run) }.disabled(run.correction != nil)
        Button("Delete", role: .destructive) { model.commands.history.delete(id: run.id) }
    }

    @ViewBuilder private var cardContent: some View {
        if compact { compactContent } else { pageContent }
    }

    private var hasSteps: Bool { !StepView.visibleSteps(run).isEmpty }

    /// Same columns, five-line preview, detail font and inset as a flyout transcription.
    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .capTop, spacing: Kit.Space.m) {
                KitStatusIcon(run.status == .completed ? .ok : run.status == .failed ? .error : run.status == .partial ? .warning : run.status.isActive ? .working : .pending,
                              label: run.status.label)
                    .frame(width: MenuBarPanelLayout.controlWidth)
                    .alignmentGuide(.capTop) { $0[.top] }
                    .panelCaptureBounds("leading-command-\(run.id)")
                Text(run.request)
                    .font(.kitBody)
                    .lineLimit(5).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .alignmentGuide(.capTop) { $0[.firstTextBaseline] - CapTop.body }
                    .panelCaptureBounds("text-command-\(run.id)")
                Color.clear.frame(width: MenuBarPanelLayout.controlWidth, height: 1)
            }
            if hasSteps {
                Button { withAnimation(Kit.Motion.base) { expanded.toggle() } } label: {
                    compactDetails
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(StepView.progress(run)); show command steps")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            } else {
                compactDetails
            }
            if !run.message.isEmpty, run.message != "\(run.steps.count) step\(run.steps.count == 1 ? "" : "s") verified" {
                compactMessage(run.message)
            }
            if let correction = run.correction { compactMessage(correction) }
            if expanded, hasSteps {
                CommandTimeline(run: run, appName: model.commands.inventoryModel.appName,
                                leadingWidth: MenuBarPanelLayout.controlWidth)
                    .padding(.top, Kit.Space.m)
            }
        }
        .panelCaptureBounds("content-command-\(run.id)")
        .padding(.horizontal, Kit.columnMargin)
        .padding(.vertical, Kit.rowInset)
    }

    private var compactDetails: some View {
        HStack(spacing: Kit.Space.m) {
            HStack(spacing: 6) {
                Text(run.status.label)
                Text(verbatim: "·").foregroundStyle(.tertiary)
                Text(verbatim: Transcripts.panelTimestamp(run.created)).monospacedDigit()
                if hasSteps {
                    Text(verbatim: "·").foregroundStyle(.tertiary)
                    Text(verbatim: StepView.progress(run)).fixedSize()
                }
            }
            .font(.kitDetail).foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelCaptureBounds("details-command-\(run.id)")
            Group {
                if hasSteps {
                    KitIconImage(.chevronRight, size: 9, weight: .semibold)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                } else { Color.clear.frame(height: 1) }
            }
            .frame(width: MenuBarPanelLayout.controlWidth)
            .panelCaptureBounds("trailing-command-\(run.id)")
        }
        .padding(.leading, MenuBarPanelLayout.controlWidth + Kit.Space.m)
        .contentShape(Rectangle())
    }

    private func compactMessage(_ message: String) -> some View {
        Text(message).font(.kitDetail).foregroundStyle(.secondary)
            .panelCaptureBounds("message-command-\(run.id)")
            .padding(.leading, MenuBarPanelLayout.controlWidth + Kit.Space.m)
            .padding(.trailing, MenuBarPanelLayout.controlWidth + Kit.Space.m)
    }

    @ViewBuilder private var pageContent: some View {
        VStack(alignment: .leading, spacing: Kit.Space.s) {
            HStack(alignment: .top, spacing: Kit.Space.s) {
                KitStatusIcon(run.status == .completed ? .ok : run.status == .failed ? .error : run.status == .partial ? .warning : [.running, .planning].contains(run.status) ? .working : .pending,
                              label: run.status.label)

                    .panelCaptureBounds("leading-command-\(run.id)")
                VStack(alignment: .leading, spacing: Kit.Space.xs) {
                    Text(run.request).font(.kitBody)
                    Text("\(run.status.label) · \(run.createdDate?.formatted(date: .omitted, time: .shortened) ?? "")")
                        .font(.kitDetail).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Menu { options } label: { KitIconImage(.more, size: 13) }.menuStyle(.button).buttonStyle(.plain).fixedSize()

                .panelCaptureBounds("trailing-command-\(run.id)")
            }
            if !run.message.isEmpty { Text(run.message).font(.kitDetail).foregroundStyle(.secondary) }
            if let correction = run.correction { Text(correction).font(.kitDetail).foregroundStyle(.secondary) }
            if let error { Text(error).font(.kitDetail).foregroundStyle(Color.kitErrorText) }
        }
        .padding(.horizontal, Kit.rowInset)
        .padding(.vertical, Kit.rowInset)
        if !StepView.visibleSteps(run).isEmpty {
            KitDisclosure(stepTitle, isExpanded: $expanded) {
                CommandTimeline(run: run, appName: model.commands.inventoryModel.appName)
            }
        }
        KitDisclosure("Diagnostics", isExpanded: $diagnostics) {
            if diagnostics {
                Text(model.commands.history.diagnostic(run)).font(.kitMono).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct CommandTimeline: View {
    let run: CommandRun
    let appName: (String) -> String
    var leadingWidth: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.m) {
            ForEach(Array(StepView.visibleSteps(run).enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: leadingWidth == MenuBarPanelLayout.controlWidth ? Kit.Space.m : Kit.Space.s) {
                    Text("\(index + 1)").font(.kitDetail).foregroundStyle(.secondary)
                        .frame(width: 22, height: 22).background(Color.kitTile, in: Circle())
                        .frame(width: leadingWidth)
                    VStack(alignment: .leading, spacing: Kit.Space.xs) {
                        Text(step.title).font(.kitBody)
                        Text("\(step.appId.map(appName) ?? step.target) · \(step.status.label)")
                            .font(.kitDetail).foregroundStyle(.secondary)
                        Text(step.reason).font(.kitDetail).foregroundStyle(.secondary)
                        if let code = step.codeText { Text(code).font(.kitDetail).foregroundStyle(.tertiary) }
                    }
                    Spacer(minLength: 0)
                    if let ms = step.milliseconds { Text("\(ms) ms").font(.kitDetail).foregroundStyle(.tertiary) }
                }
            }
        }
    }
}
