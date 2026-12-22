import SwiftUI
import DesignKit
import OperatorCore

struct CleanupGroup: View {
    @Bindable var model: AppModel

    var body: some View {
        let c = model.coordinator
        KitGroup("Dictation cleanup") {
            KitRow("Enable cleanup", detail: "Rewrite and format your dictation. Off leaves the transcription unchanged and unloads Qwen. Your options are saved.") {
                KitSwitch("Enable cleanup", isOn: $model.settings.cleanupEnabled).disabled(c.isBusy)
            }
            if model.settings.cleanupEnabled {
                KitRow("Cleanup model", detail: c.cleanupState?.message ?? "Qwen runs on the Operator server or this Mac. Requires at least 16 GB on this Mac.") {
                    KitPicker(selection: $model.settings.cleanupEngine, options: CleanupEngine.allCases.map { ($0, $0.name) })
                        .disabled(c.isBusy)
                        .accessibilityLabel("Cleanup model")
                }
                KitRow("Sentence rewrite", detail: "Fix punctuation and words that do not fit, like “the maine branch”. Off: Qwen only checks Dictionary words.") {
                    KitSwitch("Sentence rewrite", isOn: $model.settings.rewrite).disabled(c.isBusy)
                }
                KitRow("Profanity filter", detail: "Remove known swear words in the dictation language, then let Qwen repair the sentence. Keeps direct criticism. Requires Sentence rewrite.") {
                    KitSwitch("Profanity filter", isOn: $model.settings.profanityFilter).disabled(c.isBusy || !model.settings.rewrite)
                }
                KitRow("Spoken punctuation", detail: "Turn spoken symbols like dash, slash and colon into characters, e.g. “base colon 5” → base:5.") {
                    KitSwitch("Spoken punctuation", isOn: $model.settings.spokenPunctuation).disabled(c.isBusy)
                }
                KitRow("Abbreviate units", detail: "Use digits and standard symbols: three terabytes → 3 TB, one hundred percent → 100%, 250 milliseconds → 250 ms. Keeps the value unchanged.") {
                    KitSwitch("Abbreviate units", isOn: $model.settings.abbreviateUnits).disabled(c.isBusy)
                }
                if model.settings.rewrite {
                    KitRow("Paragraphs and lists", detail: "The selected model lays out what you dictate in paragraphs and lists.") {
                        KitPicker(selection: $model.settings.layout, options: [(LayoutMode.off, "Off"), (.apps, "In chosen apps"), (.everywhere, "Everywhere")]).disabled(c.isBusy)
                    }
                    if model.settings.layout == .apps {
                        KitRow("Apps with paragraphs and lists", detail: "Where your dictation is laid out, by the app you dictate in.") {
                            AppsChooserButton(apps: $model.settings.layoutApps, runs: model.history.dictations,
                                              label: "Apps with paragraphs and lists", openOnAppear: AppsChooserDemo.open)
                        }
                        .id("layout-apps")
                        .disabled(c.isBusy)
                    }
                }
            }
        }
    }
}
