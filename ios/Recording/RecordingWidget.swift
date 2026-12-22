import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct RecordingWidgetBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
    }
}

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingAttributes.self) { context in
            RecordingControls(context: context)
            .padding(12)
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    OperatorIcon(side: 20)
                        .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    IslandDuration(context: context)
                        .font(.headline.monospacedDigit())
                        .frame(width: 64, alignment: .trailing)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    RecordingControls(context: context)
                }
            } compactLeading: {
                // Five measured bars in the mark's proportions beside the timer, no separate
                // Operator mark. Expanded keeps its mark; minimal shows it paused.
                LiveBars(state: context.state, row: .island(height: 22))
                    .padding(.leading, 4)
            } compactTrailing: {
                IslandDuration(context: context)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .frame(width: 46, alignment: .leading)
            } minimal: {
                if context.state.paused {
                    OperatorIcon(side: 15)
                } else {
                    LiveBars(state: context.state, row: .island(height: 18))
                }
            }
        }
    }
}

/// The same row as the note footer: Cancel, the mic and duration, bars, and a Stop
/// as wide as the two keys on the left.
private struct RecordingControls: View {
    let context: ActivityViewContext<RecordingAttributes>

    private let height: CGFloat = 44
    private let gap: CGFloat = 8
    /// Wide enough for the clock, with the same side inset the cancel glyph has in its circle.
    private let micWidth: CGFloat = 64

    var body: some View {
        HStack(spacing: gap) {
            control("cancel", shape: AnyShape(Circle()), width: height) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
            }
            control(context.state.paused ? "resume" : "pause", shape: AnyShape(Capsule()), width: micWidth) {
                VStack(spacing: 1) {
                    Image(systemName: context.state.paused ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 13, weight: .medium))
                    RecordingDuration(context: context)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: micWidth, alignment: .center)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(width: micWidth, height: height)
            }
            WavePill(state: context.state, height: height)
                .frame(maxWidth: .infinity)
                .frame(height: height)
            control("stop", shape: AnyShape(Capsule()), width: height + gap + micWidth, fill: OperatorRecordingRed.color) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 11, height: 11)
            }
        }
    }

    private func control<S: Shape, Label: View>(_ action: String, shape: S, width: CGFloat, fill: Color? = nil, @ViewBuilder label: () -> Label) -> some View {
        return Button(intent: RecordingActionIntent(action: action)) {
            label()
                .foregroundStyle(.white)
                .frame(width: width, height: height)
                .background(fill ?? WavePill.fill, in: shape)
        }
        .buttonStyle(.plain)
        .frame(width: width, height: height)
        .id(action)
        .transition(.identity)
        .transaction { $0.animation = nil }
        .accessibilityLabel(action == "cancel" ? "Cancel recording" : action == "stop" ? "Stop recording" : action == "resume" ? "Resume recording" : "Pause recording")
    }
}

/// Give the system timer an explicit width; its expanding Text otherwise competes
/// with the icon for the narrow compact leading region and can disappear.
private struct IslandDuration: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        RecordingDuration(context: context)
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityIdentifier("islandRecordingDuration")
    }
}

private struct OperatorIcon: View {
    var side: CGFloat

    var body: some View {
        Image("OperatorIcon")
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: side, height: side)
            .accessibilityLabel("Operator")
    }
}

/// One row of bars: `count` bars of `width` with `gap`, heights in VoiceMotion points times
/// `scale`.
private struct BarRow {
    let count: Int
    let width: CGFloat
    let gap: CGFloat
    let scale: CGFloat
    /// The share of the 19 bars this row samples (centre ± span / 2): the pill the whole row, the
    /// Island's five bars the central 90 %, so its outer bars are not the engine's flat ends.
    var span: Double = 1

    /// The app's footer bars (2.5 pt wide, 2.5 pt gaps) in the opaque grey pill, as many as fit.
    static func pill(count: Int) -> BarRow {
        BarRow(count: count, width: VoiceMotion.width, gap: VoiceMotion.gap, scale: 1)
    }
    /// Five bars in the Dynamic Island (black), the centre at most `height` tall.
    static func island(height: CGFloat) -> BarRow {
        BarRow(count: 5, width: height * 0.091, gap: height * 0.14875,
               scale: height / VoiceMotion.maxHeight, span: 0.9)
    }

    var rowWidth: CGFloat { CGFloat(count) * width + CGFloat(count - 1) * gap }
    var rowHeight: CGFloat { VoiceMotion.maxHeight * scale }

    /// One snapshot (19 heights in eighths of a point) resampled to this row: the app's
    /// `VoiceBarPath.sample` over the whole row, or a linear sample of the central `span`.
    func heights(_ frame: ArraySlice<UInt8>) -> [CGFloat] {
        let values = frame.map { Double($0) / RecordingAttributes.barHeightScale }
        return (0..<count).map { index in
            let value: Double
            if span >= 1 || count < 2 {
                value = VoiceBarPath.sample(values, index: index, count: count)
            } else {
                let position = Double(VoiceMotion.count - 1) / 2 + (Double(index) / Double(count - 1) - 0.5) * span * Double(VoiceMotion.count - 1)
                let lower = Int(position)
                let upper = min(lower + 1, values.count - 1)
                value = values[lower] + (values[upper] - values[lower]) * (position - Double(lower))
            }
            return max(width, value * scale)
        }
    }
}

/// The bars of every surface: the newest snapshot, each bar oscillating to its new height (five
/// legs of easeInOut over 1.05 s, so the row keeps moving between updates and ends on the target),
/// delayed 16 ms per bar from the centre outward and varied ±20 % per bar; still while paused and
/// in Always-On.
private struct LiveBars: View {
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    var state: RecordingAttributes.ContentState
    var row: BarRow

    var body: some View {
        let bars = state.paused ? [] : state.bars ?? []
        let heights = bars.count == VoiceMotion.count ? row.heights(bars[...])
            : Array(repeating: row.width, count: row.count)
        HStack(spacing: row.gap) {
            ForEach(0..<row.count, id: \.self) { i in
                Capsule()
                    .fill(.white.opacity(state.paused ? 0.6 : 0.92))
                    .frame(width: row.width, height: heights[i])
                    .animation(luminanceReduced || state.paused ? nil : glide(bar: i), value: heights[i])
            }
        }
        .frame(width: row.rowWidth, height: row.rowHeight)
        .accessibilityHidden(true)
    }

    /// Bar `bar`'s move to its new height: easeInOut there and back in five legs (2n − 1 for n = 3,
    /// so the move ends on the new height; WidgetKit replays `repeatCount` with `autoreverses`)
    /// over the state's duration, varied per bar so the bars do not settle in unison, delayed by
    /// 16 ms times the bar's distance from the centre.
    private func glide(bar: Int) -> Animation {
        let variety = 1 + 0.2 * sin(Double(bar) * 2.399 + 0.7)
        let duration = min(2, state.heightAnimation * variety)
        let centre = Double(row.count - 1) / 2
        return Animation.easeInOut(duration: duration / 6).repeatCount(5, autoreverses: true)
            .delay(abs(Double(bar) - centre) * 0.016)
    }
}

/// The app's recording waveform pill (NotesView `RecordingWave`): an opaque grey capsule as tall
/// as the controls, the app's 2.5 pt bars and gaps inside its 14.5 pt inset, as many bars as fit
/// the pill's width (`VoiceBarPath.count`, as in the app). The cancel and mic keys use the same
/// opaque grey; Always-On keeps it and draws the bars still.
private struct WavePill: View {
    /// The app's pill grey (white 0.14 over black) as an opaque colour.
    static let fill = Color(white: 0.14)
    var state: RecordingAttributes.ContentState
    var height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let count = VoiceBarPath.count(in: proxy.size)
            LiveBars(state: state, row: .pill(count: count))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .padding(.horizontal, (height - 15) / 2)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(Self.fill, in: Capsule())
    }
}

private struct RecordingDuration: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        Group {
            if context.state.paused {
                Text(Self.clock(context.state.elapsed))
            } else {
                Text(timerInterval: (context.state.timerOrigin ?? context.attributes.started)...Date.distantFuture, countsDown: false)
            }
        }
        .monospacedDigit()
        // WidgetKit supports explicit identity/nil animation, not Transaction cancellation.
        // Scope this to the clock; the sibling bars retain their own animation.
        .contentTransition(.identity)
        .transition(.identity)
        .animation(nil, value: context.state.paused)
        .animation(nil, value: context.state.timerOrigin)
        .animation(nil, value: context.state.paused ? context.state.elapsed : 0)
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

private enum OperatorRecordingRed {
    static let color = Color(red: 1, green: 0x45 / 255, blue: 0x3A / 255)
}
