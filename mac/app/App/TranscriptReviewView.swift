import SwiftUI
import AVFoundation
import DesignKit
import OperatorCore

/// Review changes labels only. Original evidence and delivered text stay immutable.
struct TranscriptReviewView: View {
    let history: TranscriptHistory
    let run: Run
    var scrollTo: String?
    var close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var detail: TranscriptArchive.Detail?
    @State private var recognition = TranscriptReviewDraft(original: nil)
    @State private var formatting = TranscriptReviewDraft(original: nil)
    @State private var fault: TranscriptArchive.Fault.Source?
    @State private var error: String?
    @State private var saving = false
    @State private var deleting = false
    @State private var player: AVAudioPlayer?
    @State private var playing = false
    @State private var position = 0.0
    @State private var seeking = false
    @State private var stageLimit = 30
    @State private var detailsOpen = false
    @State private var timingsOpen = false
    @State private var historyOpen = false

    private var originalRecognition: String? { run.extra["recognition"]?.string }
    private var savedRecognition: TranscriptArchive.Correction? { detail?.corrections.last { $0.stage == .recognition } }
    private func done() { if let close { close() } else { dismiss() } }

    var body: some View {
        ScrollViewReader { proxy in
            KitScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let error { KitNotice(error, tone: .error) }
                    recording
                    faultSection
                    reviewSection(.recognition, title: "Recognition", hint: AppTexts.recognitionHint(run), draft: $recognition)
                    reviewSection(.formatting, title: "Formatting", hint: "The text delivered after formatting.", draft: $formatting)
                        .id("formatting")
                    KitGroup {
                        KitDisclosure("Timing details", isExpanded: $timingsOpen) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(TranscriptReviewTimings.stages(run)) { timing in timingRow(timing) }
                                Text("Work times can overlap. They are not added into an overall total. Model invocation times are shown only when recorded.")
                                    .font(.kitDetail).foregroundStyle(.secondary)
                            }
                        }
                        KitDisclosure("Originals and diagnostics", isExpanded: $detailsOpen) {
                            originals
                        }
                        KitDisclosure("Review history", isExpanded: $historyOpen) { audit }
                    }.id("details")
                    HStack {
                        Text("Stored only on this Mac").font(.kitDetail).foregroundStyle(.secondary)
                        Spacer()
                        Button("Delete transcription…", role: .destructive) { deleting = true }.buttonStyle(.kit)
                    }
                }
                .frame(maxWidth: Kit.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Kit.columnContent)
                .padding(.vertical, Kit.columnMargin)
                .id("bottom")
            }
            #if DEBUG
            .onScrollGeometryChange(for: String.self) { geometry in
                "offset=\(geometry.contentOffset.y) content=\(geometry.contentSize.height) viewport=\(geometry.containerSize.height) insets=\(geometry.contentInsets)"
            } action: { _, geometry in
                if MacDemo.enabled, MacDemo.scroll == "bottom" || MacDemo.scroll == "middle" { print("review-scroll: \(geometry)") }
            }
            #endif
            .scrollIndicators(.never)
            .scrollEdgeEffectHidden(true, for: .vertical)
            .kitTopBar {
                PageBar(title: "Review transcription") {
                    KitToolbarGroup { Button("Done") { done() }.keyboardShortcut(.cancelAction) }
                }
            }
            .task {
                await reload(resetEditors: true)
                #if DEBUG
                let scrollTo = scrollTo ?? (MacDemo.enabled ? MacDemo.scroll : nil)
                if MacDemo.enabled, scrollTo == "middle" || scrollTo == "bottom" {
                    // Let the loaded editors and production host settle before positioning the fixture.
                    try? await Task.sleep(for: .milliseconds(200))
                }
                #endif
                if let scrollTo {
                    detailsOpen = scrollTo == "evidence"; historyOpen = scrollTo == "history"; timingsOpen = scrollTo == "timings"
                    if scrollTo == "bottom" { proxy.scrollTo("bottom", anchor: .bottom) }
                    else if scrollTo == "middle" { proxy.scrollTo("bottom", anchor: .center) }
                    else { proxy.scrollTo(scrollTo == "formatting" ? "formatting" : "details", anchor: .top) }
                }
                #if DEBUG
                if MacDemo.enabled, ProcessInfo.processInfo.environment["OPERATOR_UI_REVIEW_DIRTY"] == "1" {
                    recognition.text += " Send it today."
                }
                if MacDemo.enabled, ProcessInfo.processInfo.environment["OPERATOR_UI_REVIEW_PLAY"] == "1" { play() }
                #endif
            }
        }
        .background(Color.kitContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if DEBUG
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if MacDemo.enabled { TranscriptReviewProbe.reviewSizes[run.id] = size }
        }
        #endif
        .onDisappear { player?.stop(); playing = false }
        .task(id: playing) {
            while playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if !seeking { position = player?.currentTime ?? 0 }
                if player?.isPlaying != true { playing = false }
            }
        }
        .confirmationDialog("Delete this transcription, recording and all corrections?", isPresented: $deleting) {
            Button("Delete transcription", role: .destructive) {
                Task {
                    do { player?.stop(); try await history.delete(run.id); done() }
                    catch { self.error = "Could not delete transcription: \(error)" }
                }
            }
        }
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button(playing ? "Pause" : "Play recording", systemImage: playing ? "pause.fill" : "play.fill") { play() }
                    .buttonStyle(.kit).disabled(player == nil).accessibilityIdentifier("review-play")
                if let player {
                    Slider(value: $position, in: 0...max(player.duration, 0.01)) { editing in
                        seeking = editing
                        if !editing { player.currentTime = position }
                    }
                        .accessibilityLabel("Recording position")
                    Text(String(format: "%.1f / %.1f s", position, player.duration))
                        .font(.kitDetail.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                } else {
                    Text(audioDescription).font(.kitDetail).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if detail?.audio == .missing || detail?.audio == .incomplete {
                        Button("Retry", systemImage: "arrow.clockwise") { Task { await reload(resetEditors: false) } }.buttonStyle(.kit)
                    }
                }
            }
            HStack(alignment: .top, spacing: 24) {
                ForEach(TranscriptReviewTimings.summary(run)) { timing in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(timing.label).font(.kitDetail).foregroundStyle(.secondary)
                        Text(timing.value).font(.kitLabel.monospacedDigit())
                    }.help(timing.note)
                }
            }
        }
    }

    private var faultSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Where it went wrong").font(.kitSection)
                Spacer()
                KitPicker(selection: Binding(get: { fault }, set: markFault), options: [
                    (nil, "Not marked"),
                    (.recognition, "Recognition"),
                    (.formatting, "Formatting"),
                    (.both, "Both"),
                    (.neither, "Nothing wrong"),
                ]).accessibilityIdentifier("review-fault")
            }
            Text(faultHint).font(.kitDetail).foregroundStyle(.secondary)
        }.disabled(saving || detail == nil || history.archive == nil)
    }
    private func isWrong(_ stage: TranscriptArchive.Correction.Stage) -> Bool { fault?.isWrong(stage) == true }
    private var faultHint: String {
        switch fault {
        case .recognition: "The original transcript was wrong. Formatting used that transcript."
        case .formatting: "The original transcript was right. Formatting changed the words or layout."
        case .both: "Both stages made mistakes. Formatting uses your corrected transcript."
        case .neither: "The delivered text is right."
        case nil: "Mark a stage as wrong to correct it. A recognition error also spoils formatting."
        }
    }
    private func markFault(_ source: TranscriptArchive.Fault.Source?) {
        guard let source, source != fault, history.archive != nil else { return }
        let previous = fault
        fault = source
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await history.markFault(run.id, source: source)
                await reload(resetEditors: false)
            } catch { fault = previous; self.error = "Could not save where it went wrong: \(error)" }
        }
    }

    private func reviewSection(_ stage: TranscriptArchive.Correction.Stage, title: String, hint: String,
                               draft: Binding<TranscriptReviewDraft>) -> some View {
        let wrong = isWrong(stage)
        let value = stage == .recognition ? (originalRecognition ?? "Unavailable for this record.")
            : (run.extra["interrupted"] == nil ? run.text : "No final result was saved.")
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.kitSection)
                Spacer()
                Text(sectionStatus(stage, draft: draft.wrappedValue)).font(.kitDetail)
                    .foregroundStyle(wrong && draft.wrappedValue.isDirty ? Color.kitWarningIcon : .secondary)
                    .accessibilityIdentifier("review-\(stage.rawValue)-state")
                if !wrong {
                    Button("Mark as wrong") { markFault(.marking(stage, wrong: fault)) }
                        .buttonStyle(.kit).accessibilityIdentifier("review-\(stage.rawValue)-wrong")
                }
            }
            Text(hint).font(.kitDetail).foregroundStyle(.secondary)
            Text(value).font(.kitBody).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if wrong { correction(stage, title: title, draft: draft) }
        }.disabled(saving || detail == nil)
    }
    private func sectionStatus(_ stage: TranscriptArchive.Correction.Stage, draft: TranscriptReviewDraft) -> String {
        if isWrong(stage) { return draft.isDirty ? "Unsaved changes" : (draft.saved == nil || draft.saved?.approvedUnchanged == true ? "Not corrected" : "Corrected") }
        // Recognition is right when only formatting went wrong. Formatting fed a wrong recognition stays unmarked.
        return fault == .neither || (stage == .recognition && fault == .formatting) ? "Right" : "Not marked"
    }
    @ViewBuilder private func correction(_ stage: TranscriptArchive.Correction.Stage, title: String,
                                         draft: Binding<TranscriptReviewDraft>) -> some View {
        Text("Correction").font(.kitLabel).padding(.top, 6)
        if stage == .formatting {
            DisclosureGroup("Input for this correction") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(formatting.input ?? "Input unavailable. Save recognition first, then use it here.")
                        .font(.kitBody).textSelection(.enabled)
                    HStack {
                        Button("Use original recognition") {
                            formatting.input = originalRecognition; formatting.inputSource = "recognition-assembly"
                        }.disabled(originalRecognition == nil)
                        Button("Use corrected recognition") {
                            let next = TranscriptReviewDraft.formattingInput(original: originalRecognition, recognition: savedRecognition)
                            formatting.input = next.input; formatting.inputSource = next.source
                        }.disabled(savedRecognition == nil)
                    }.buttonStyle(.kit)
                    Text("This input stays attached to the formatting correction. Later recognition edits do not change it.")
                        .font(.kitDetail).foregroundStyle(.secondary)
                }.padding(.top, 6)
            }.font(.kitDetail).foregroundStyle(.secondary)
            if let savedRecognition, formatting.input != savedRecognition.target {
                Text("This formatting correction uses a different input than your corrected recognition.")
                    .font(.kitDetail).foregroundStyle(Color.kitWarningIcon)
            }
        }
        ReviewTextEditor(text: draft.text, label: title)
        if stage == .recognition && draft.wrappedValue.isDirty {
            Text("If you save the same spelling correction in two recordings, Operator can suggest it in Dictionary. You choose what to add.")
                .font(.kitDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 8) {
            Button("Save correction") { save(stage, unchanged: false) }.buttonStyle(.kitPrimary)
                .accessibilityIdentifier("review-\(stage.rawValue)-save")
            Spacer(minLength: 0)
        }
        .disabled(saving || detail == nil || history.archive == nil || (stage == .formatting && formatting.input == nil))
    }

    private static func faultName(_ source: TranscriptArchive.Fault.Source) -> String {
        switch source {
        case .recognition: "Recognition"
        case .formatting: "Formatting"
        case .both: "Both"
        case .neither: "Nothing wrong"
        }
    }
    private func timingRow(_ timing: TranscriptReviewTimings.Measurement) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(timing.label); Spacer(); Text(timing.value).monospacedDigit() }.font(.kitLabel)
            Text(timing.note).font(.kitDetail).foregroundStyle(.secondary)
        }
    }
    private var originals: some View {
        VStack(alignment: .leading, spacing: 12) {
            original("Original recognition", text: originalRecognition ?? "Unavailable for this record.")
            original("Final delivered text", text: run.extra["interrupted"]?.string ?? run.text)
            if let source = run.extra["recognitionSource"]?.string { Text(source).font(.kitDetail).foregroundStyle(.secondary) }
            Text("Exact calls before deterministic rules are retained below, including overlapping live drafts and fallback attempts. Missing evidence has not been reconstructed.")
                .font(.kitDetail).foregroundStyle(.secondary)
            if detail?.stages.isEmpty != false { Text("No stage evidence recorded.").font(.kitDetail) }
            ForEach(Array((detail?.stages ?? []).prefix(stageLimit))) { entry in
                DisclosureGroup(stageTitle(entry.fields)) { evidence(entry.fields) }.font(.kitLabel)
            }
            if (detail?.stages.count ?? 0) > stageLimit { Button("Show more stages") { stageLimit += 30 }.buttonStyle(.kit) }
            DisclosureGroup("Stored recording metadata") { Text(json(run.stored)).font(.kitMono).textSelection(.enabled) }
            Text("Record: \(run.id)").font(.kitDetail).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
    private func original(_ label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.kitLabel)
            Text(text).font(.kitBody).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var audit: some View {
        VStack(alignment: .leading, spacing: 12) {
            if detail?.corrections.isEmpty != false, detail?.faults.isEmpty != false { Text("No reviews yet.").font(.kitDetail) }
            ForEach((detail?.faults ?? []).reversed()) { fault in
                VStack(alignment: .leading, spacing: 4) {
                    Text("Went wrong · \(Self.faultName(fault.source))").font(.kitLabel)
                    Text(fault.created).font(.kitDetail).foregroundStyle(.secondary)
                }
            }
            ForEach((detail?.corrections ?? []).reversed()) { correction in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(correction.stage.rawValue.capitalized) · \(correction.approvedUnchanged ? "Original approved" : "Correction approved")").font(.kitLabel)
                    Text(correction.created).font(.kitDetail).foregroundStyle(.secondary)
                    Text(correction.target).font(.kitBody).textSelection(.enabled)
                    if let input = correction.input { Text("Saved input: " + input).font(.kitDetail).textSelection(.enabled) }
                    if let source = correction.inputSource { Text(source).font(.kitDetail).foregroundStyle(.secondary) }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func save(_ stage: TranscriptArchive.Correction.Stage, unchanged: Bool) {
        let draft = stage == .recognition ? recognition : formatting
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await history.saveCorrection(run.id, stage: stage, draft: draft, unchanged: unchanged)
                guard await reload(resetEditors: false) else { return }
                if let saved = detail?.corrections.last(where: { $0.stage == stage }) {
                    if stage == .recognition {
                        recognition.didSave(saved)
                        let next = TranscriptReviewDraft.formattingInput(original: originalRecognition, recognition: saved)
                        formatting.follow(input: next.input, inputSource: next.source)
                    } else { formatting.didSave(saved) }
                }
            } catch { self.error = "Review could not be saved: \(error)" }
        }
    }
    @discardableResult private func reload(resetEditors: Bool) async -> Bool {
        await history.flush()
        guard let archive = history.archive else { error = history.saveError ?? "Archive unavailable"; return false }
        do {
            detail = try await Task.detached { try archive.detail(run.id) }.value
            guard detail != nil else { error = "This transcription is no longer in the archive."; return false }
            fault = detail?.fault
            if resetEditors {
                recognition = TranscriptReviewDraft(original: originalRecognition, saved: savedRecognition)
                let input = TranscriptReviewDraft.formattingInput(original: originalRecognition, recognition: savedRecognition)
                formatting = TranscriptReviewDraft(original: run.extra["interrupted"] == nil ? run.text : nil,
                    saved: detail?.corrections.last { $0.stage == .formatting }, input: input.input, inputSource: input.source)
            }
            if player == nil, case .available(let url) = detail?.audio {
                do { player = try AVAudioPlayer(contentsOf: url); player?.prepareToPlay() }
                catch { self.error = "Recording could not be opened: \(error)" }
            }
            return true
        } catch { self.error = "Review could not be opened: \(error)"; return false }
    }
    private var audioDescription: String {
        switch detail?.audio {
        case .available: "Original recording"
        case .missing: "Recording missing or still saving."
        case .incomplete: "Recording incomplete or still saving."
        case .failed(let message): "Recording save failed: \(message)"
        case .unavailable: "No recording retained for this older record."
        case nil: "Loading recording…"
        }
    }
    private func play() {
        if playing { player?.pause(); playing = false; return }
        guard let player else { return }
        if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }
        guard player.play() else { error = "Recording could not be played."; return }
        playing = true
    }
    private func stageTitle(_ fields: StoredJSON) -> String {
        [fields["stage"]?.string ?? "Stage", fields["kind"]?.string, fields["status"]?.string, fields["location"]?.string]
            .compactMap { $0 }.joined(separator: " · ")
    }
    private func evidence(_ fields: StoredJSON) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Invocation time: " + (TranscriptReviewTimings.valid(fields["seconds"]?.number).map { String(format: "%.2f s", $0) } ?? "Not recorded"))
                .font(.kitDetail).foregroundStyle(.secondary)
            Text(json(fields)).font(.kitMono).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func json(_ value: StoredJSON) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "Unavailable"
    }
}

/// Multiline counterpart of KitTextField / Dictionary DetailField: one raised field and hairline.
private struct ReviewTextEditor: View {
    @Binding var text: String
    let label: String
    @FocusState private var focused: Bool
    var body: some View {
        TextEditor(text: $text)
            .font(.kitBody).scrollContentBackground(.hidden)
            .focused($focused)
            .padding(8).frame(height: 86)
            .background(Color.kitRaised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(focused ? Color.primary.opacity(0.35) : Color.kitBorder, lineWidth: focused ? 1 : 0.5)
            }
            .accessibilityLabel(label).accessibilityIdentifier("review-\(label.lowercased())-editor")
    }
}
