import SwiftUI
import UIKit

/// Colors from the design mockup (../design/src/styles.css, round 2).
struct KeyboardTheme {
    let key: Color, keyEdge: Color, keyShadow: Color, text: Color, background: Color, hint: Color
    let delete: Color, teal: Color, orange: Color
    /// Done while searching emoji: Apple's blue (#0a84ff, #007aff in light).
    var done: Color { Color(uiColor: .systemBlue) }
    /// The suggestion bar's dividers, as subtle as Apple's (measured: 1 × 24 pt, about 8% of the text
    /// color over the sheet).
    var divider: Color { text.opacity(0.08) }
    /// The dictation key while recording: Apple's recording red (red, not orange).
    let record: Color

    static func of(_ scheme: ColorScheme) -> KeyboardTheme {
        scheme == .dark
            ? KeyboardTheme(key: Color(red: 64 / 255, green: 64 / 255, blue: 68 / 255), keyEdge: .white.opacity(0.1),
                            keyShadow: .black.opacity(0.35), text: Color(red: 242 / 255, green: 242 / 255, blue: 244 / 255),
                            background: Color(red: 24 / 255, green: 24 / 255, blue: 26 / 255),
                            hint: Color(red: 235 / 255, green: 235 / 255, blue: 245 / 255).opacity(0.38),
                            delete: Color(red: 184 / 255, green: 50 / 255, blue: 31 / 255),
                            teal: Color(red: 95 / 255, green: 212 / 255, blue: 191 / 255),
                            orange: Color(red: 1, green: 138 / 255, blue: 61 / 255),
                            record: Color(red: 1, green: 69 / 255, blue: 58 / 255))
            : KeyboardTheme(key: Color(red: 251 / 255, green: 251 / 255, blue: 252 / 255), keyEdge: .white.opacity(0.6),
                            keyShadow: .black.opacity(0.13), text: Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255),
                            background: Color(red: 212 / 255, green: 214 / 255, blue: 220 / 255),
                            hint: Color(red: 60 / 255, green: 60 / 255, blue: 67 / 255).opacity(0.4),
                            delete: Color(red: 214 / 255, green: 64 / 255, blue: 42 / 255),
                            teal: Color(red: 31 / 255, green: 174 / 255, blue: 150 / 255),
                            orange: Color(red: 240 / 255, green: 112 / 255, blue: 31 / 255),
                            record: Color(red: 1, green: 59 / 255, blue: 48 / 255))
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = KeyboardTheme.of(scheme)
        GeometryReader { geometry in
            let width = geometry.size.width
            let live = model.state == .recording || model.state == .transcribing
            let emoji = model.emojiOpen && !model.minimal && !live
            // Searching emoji: the letters are back, and they type the query.
            let searching = emoji && model.emojiSearching
            let grid = emoji && !searching
            let progress = live ? 1 : model.dictate
            let keys = grid ? [] : model.minimal
                ? KeyboardLayout.minimalKeys(width: width, recording: live)
                : KeyboardLayout.keys(width: width, numbers: model.numbers, symbols: model.symbols, recording: live, search: searching)
            let areaHeight = grid || !model.minimal ? KeyboardLayout.height : KeyboardLayout.minimalHeight
            // Keys at the bottom at their fixed size; the handle band at the top; in full mode the
            // suggestion words centred (as on Apple's keyboard) between the band and the keys.
            let keysTop = geometry.size.height - KeyboardMetrics.bottom - areaHeight
            // After a globe switch iOS's sheet reaches 17 pt above the keyboard (model.sheetMargin);
            // the keyboard is then 17 pt shorter and that much of its handle band is iOS's.
            let band = KeyboardMetrics.handleBand - model.topCut
            // The words' row starts 17 pt below the handle, as all content.
            let wordsY = band + KeyboardMetrics.handleClear - KeyboardMetrics.wordsInk + KeyboardMetrics.strip / 2
            ZStack(alignment: .topLeading) {
                let stripY = wordsY
                if emoji {
                    // The emoji view's strip is its search field, as on Apple's keyboard.
                    EmojiSearchBar(model: model, theme: theme)
                        .frame(width: width - 2 * KeyboardMetrics.searchFieldSide, height: KeyboardMetrics.searchFieldHeight)
                        .position(x: width / 2, y: stripY)
                        .opacity(model.notice == nil ? 1 : 0)
                } else if model.wantsSuggestions && !model.minimal {
                    StripView(model: model, theme: theme)
                        .frame(width: width, height: KeyboardMetrics.strip)
                        .position(x: width / 2, y: stripY)
                        .opacity(model.notice == nil ? 1 : 0)  // the notice replaces it
                }
                if searching {
                    EmojiResultsRow(model: model, theme: theme)
                        .frame(width: width, height: KeyboardMetrics.searchResults)
                        .position(x: width / 2, y: keysTop - KeyboardMetrics.gap - KeyboardMetrics.searchResults / 2)
                }
                ZStack(alignment: .topLeading) {
                    if grid {
                        EmojiPanel(model: model, theme: theme)
                            .frame(width: width, height: KeyboardLayout.height)
                    } else {
                        ForEach(keys) { key in
                            if Self.bottomSlot(key.id) {
                                // No animation on the key's frame: the frames never change with
                                // dictation (MorphKey animates its own marks and colours), only
                                // with the layout, and a frame animation then slid the bottom row
                                // in from the keyboard's first, empty layout every time it opened
                                //.
                                MorphKey(key: key, progress: progress, colorProgress: live ? 1 : model.dictateColor, model: model, theme: theme)
                                    .frame(width: key.frame.width, height: key.frame.height)
                                    .offset(x: key.frame.minX, y: key.frame.minY)
                            } else {
                                KeyFace(key: key, model: model, theme: theme)
                                    .frame(width: key.frame.width, height: key.frame.height)
                                    .offset(x: key.frame.minX, y: key.frame.minY)
                            }
                        }
                        // All touches go to one UIKit view (TouchSurface.swift); the faces only draw.
                        // contentShape: the whole area takes touches, gaps included (without it SwiftUI only
                        // passed on touches over the drawn keys: the log showed no gap tap in 40).
                        TouchSurface(model: model, keys: keys)
                            .frame(width: width, height: areaHeight)
                            .contentShape(Rectangle())
                    }
                }
                .frame(width: width, height: areaHeight, alignment: .topLeading)
                .offset(y: keysTop)
                // The handle's column, from the top padding through the padding under the bar
                // (down to the suggestions, the keys or the dictation bar). The rest of that
                // band does not take taps or swipes.
                // The search field is taller than the words: the handle's column ends at its top.
                let handleArea = emoji ? stripY - KeyboardMetrics.searchFieldHeight / 2
                    : band + KeyboardMetrics.handleClear - (model.wantsSuggestions && !model.minimal ? KeyboardMetrics.wordsInk : 0)
                Handle(model: model, theme: theme)
                    .frame(width: width, height: handleArea)
                // A short notice (no connection, Full Access, an app error): over the strip; in
                // compact mode in the room above the keys; in minimal mode over the bar.
                if let notice = model.notice {
                    NoticePill(text: notice, theme: theme)
                        .position(x: width / 2, y: model.minimal ? keysTop + KeyboardMetrics.keyHeight / 2
                                  : model.wantsSuggestions || emoji ? stripY : (band + keysTop) / 2)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .topLeading)
            // A marker for the UI tests on the phone (DeviceUITests): the keyboard's frame.
            .overlay {
                Color.clear.accessibilityElement().accessibilityIdentifier("operatorKeyboard")
                    .accessibilityLabel("Operator keyboard").allowsHitTesting(false)
            }
            // No background of our own: iOS draws its keyboard sheet (glass, rounded top, light
            // edge) behind every keyboard and under the globe/mic strip, so the keys sit on it.
        }
        .environment(\.trackpad, model.trackpad)
        // No animation in the keyboard may take longer than 100 ms. Any animation that
        // reaches this view (explicit or implicit) becomes a 100 ms ease-out.
        .transaction { transaction in
            if transaction.animation != nil { transaction.animation = .easeOut(duration: 0.1) }
        }
    }

    /// The five keys that morph into the recording row. Letter keys do not.
    private static func bottomSlot(_ id: String) -> Bool {
        switch id {
        case "numbers", "emoji", "space", "period", "return", "bar-cancel", "bar-pause", "bar-stop": return true
        default: return false
        }
    }
}

// MARK: Keys

private struct TrackpadKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// While space is held as a trackpad, the keys go blank.
    var trackpad: Bool {
        get { self[TrackpadKey.self] }
        set { self[TrackpadKey.self] = newValue }
    }
}


/// A keycap: soft dark key with a faint top edge and a shadow; lowercase letters sit a little
/// higher so their ink is centred (measured in the mockup).
struct KeyCap<Content: View>: View {
    var fill: Color
    let theme: KeyboardTheme
    var pressed = false
    @ViewBuilder var content: Content
    @Environment(\.trackpad) private var trackpad

    var body: some View {
        // Plain shapes only: a blurred .shadow or .brightness makes iOS draw every key offscreen
        // at 3x, which cost about 40 MB and got the keyboard killed (limit about 60 MB).
        let shape = RoundedRectangle(cornerRadius: KeyboardMetrics.keyRadius, style: .continuous)
        ZStack {
            if !trackpad {
                shape.fill(theme.keyShadow).offset(y: 1)  // the shadow: a solid shape below (softened)
            }
            shape.fill(trackpad ? theme.key.opacity(0.55) : fill)
            if pressed { shape.fill(Color.white.opacity(0.14)) }
            // A light edge along the rounded top, like the mockup's inner highlight (inset 0 1px
            // 0); it fades out where the corner rounding ends, never running down the sides.
            shape.strokeBorder(LinearGradient(stops: [.init(color: trackpad ? .clear : theme.keyEdge, location: 0),
                                                      .init(color: trackpad ? .clear : theme.keyEdge.opacity(0.5), location: KeyboardMetrics.keyRadius / KeyboardMetrics.keyHeight * 0.6),
                                                      .init(color: .clear, location: KeyboardMetrics.keyRadius / KeyboardMetrics.keyHeight)],
                                               startPoint: .top, endPoint: .bottom),
                               lineWidth: 1)
            content.opacity(trackpad ? 0 : 1)
        }
        .frame(height: KeyboardMetrics.keyHeight)
        .contentShape(Rectangle())
    }
}

/// A key's drawing (touches are TouchSurface's): lit while pressed, letters in the shift state,
/// the top row's numbers in the corner (large while swiped down).
private struct KeyFace: View {
    let key: KeySpec
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme

    var body: some View {
        let pressed = model.pressedKeys.contains(key.id)
        switch key.kind {
        case .character(let character, let number):
            let swiped = model.swipedKey == key.id
            let label = swiped ? (number ?? character) : ((model.shift || model.capsLock) && !model.numbers ? character.uppercased() : character)
            let letter = character.first?.isLetter == true
            KeyCap(fill: theme.key, theme: theme, pressed: pressed) {
                ZStack(alignment: .topTrailing) {
                    Text(label)
                        .font(.system(size: letter || swiped ? 23 : 21))
                        // Lowercase letters sit low in the line; lifted so their ink is centred.
                        .padding(.bottom, letter && !swiped ? (label == character ? 6 : 2) : 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(theme.text)
                    if let number, !swiped {
                        Text(number).font(.system(size: 10)).foregroundStyle(theme.hint)
                            .padding(.top, KeyboardMetrics.cornerMarkTop).padding(.trailing, KeyboardMetrics.cornerMarkTrailing)
                    }
                }
            }
        case .shift:
            if model.numbers {
                // Number mode: the symbols page and back, as on iOS.
                KeyCap(fill: theme.key, theme: theme, pressed: pressed) {
                    Text(model.symbols ? "123" : "#+=").font(.system(size: 16)).padding(.bottom, 1).foregroundStyle(theme.text)
                }
            } else {
                let on = model.shift || model.capsLock
                KeyCap(fill: on ? theme.text : theme.key, theme: theme, pressed: pressed && !on) {
                    Image(systemName: model.capsLock ? "capslock.fill" : model.shift ? "shift.fill" : "shift").font(.system(size: 19))
                        .foregroundStyle(on ? theme.key : theme.text)
                }
            }
        case .delete:
            KeyCap(fill: theme.key, theme: theme, pressed: pressed) {  // grey like the other keys
                Image(systemName: "delete.left").font(.system(size: 19)).foregroundStyle(theme.text)
            }
        case .done:
            // Apple's blue with a white check: back to the letters.
            KeyCap(fill: theme.done, theme: theme, pressed: pressed) {
                Image(systemName: "checkmark").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
            }
            .accessibilityLabel("Done")
        case .numbers, .emoji, .space, .returnKey, .barCancel, .barPause, .barStop:
            EmptyView()  // the bottom row draws these itself
        }
    }
}

/// The handle at the top centre (36 × 5 pt, like iOS's sheet grabber, 17 pt below the sheet edge):
/// a tap switches between the full and the minimal keyboard. Only the bar and the padding above
/// and below it take the tap.
private struct Handle: View {
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme

    var body: some View {
        ZStack(alignment: .top) {
            HandleSurface(model: model)
            Capsule().fill(theme.text.opacity(0.25)).frame(width: HandleView.barWidth, height: 5)
                // 17 pt below the sheet edge, with or without iOS's 17 pt band (the spacing of
                // Safari's address bar with the band, 17 above and 21 to the keys, everywhere).
                .padding(.top, max(0, KeyboardMetrics.handleTop - model.sheetMargin))
                .allowsHitTesting(false)
        }
        .accessibilityElement()
        .accessibilityLabel(model.minimal ? "Full keyboard" : "Minimal keyboard")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.setMinimal(!model.minimal) }
        .accessibilityIdentifier("handle")
    }
}

/// The bottom row. Idle marks slide down and fade; the recording marks drop
/// in from above. Faces fade toward the recording colours in 100 ms. While recording, the
/// duration key pauses the mic, the waveform types a space, and period stays a period.
private struct MorphKey: View {
    let key: KeySpec
    let progress: CGFloat
    let colorProgress: CGFloat
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme
    @Environment(\.trackpad) private var trackpad

    private enum Slot { case cancel, time, wave, period, stop }

    private var slot: Slot {
        switch key.id {
        case "numbers", "bar-cancel": return .cancel
        case "emoji", "bar-pause": return .time
        case "space": return .wave
        case "period": return .period
        default: return .stop
        }
    }

    var body: some View {
        let pressed = model.pressedKeys.contains(key.id)
        let p = min(1, max(0, progress))
        let c = min(1, max(0, colorProgress))
        let shape = RoundedRectangle(cornerRadius: KeyboardMetrics.keyRadius, style: .continuous)
        let recordingFill = slot == .stop ? theme.record : theme.text
        let fill = trackpad ? theme.key.opacity(0.55) : theme.key.mix(with: recordingFill, amount: c)
        let ink = theme.text.mix(with: theme.background, amount: c)
        let stopInk = theme.text.mix(with: .white, amount: c)
        let glide: Animation? = model.dictatePhase == .scrub ? nil : .easeOut(duration: 0.1)
        ZStack {
            if !trackpad {
                shape.fill(theme.keyShadow.opacity(Double(1 - c))).offset(y: 1)
                    .animation(.easeOut(duration: 0.1), value: c)
            }
            shape.fill(fill)
                .animation(.easeOut(duration: 0.1), value: c)
            if pressed && !trackpad { shape.fill(Color.white.opacity(0.14)) }
            if !trackpad {
                shape.strokeBorder(LinearGradient(stops: [.init(color: theme.keyEdge, location: 0),
                                                          .init(color: theme.keyEdge.opacity(0.5), location: KeyboardMetrics.keyRadius / KeyboardMetrics.keyHeight * 0.6),
                                                          .init(color: .clear, location: KeyboardMetrics.keyRadius / KeyboardMetrics.keyHeight)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .opacity(Double(1 - c))
                    .animation(.easeOut(duration: 0.1), value: c)
            }
            if !trackpad {
                marks(ink: ink, stopInk: stopInk, progress: p)
                    .animation(glide, value: p)
            }
        }
        .frame(height: KeyboardMetrics.keyHeight)
        .clipped()
        .accessibilityLabel(label)
        .accessibilityIdentifier(key.id)
    }

    private var label: String {
        let live = model.state == .recording || model.state == .transcribing
        switch slot {
        case .cancel: return live ? "Cancel" : (model.numbers ? "Letters" : "Numbers")
        case .time: return live ? (model.paused ? "Resume" : "Pause") + ", " + clock(model.elapsed) : "Emoji"
        case .wave: return "Space"
        case .period: return "Period"
        case .stop: return live ? "Stop" : "Return"
        }
    }

    /// Idle marks slide down; recording marks drop from above. Period does not travel: it stays a period.
    private func marks(ink: Color, stopInk: Color, progress p: CGFloat) -> some View {
        ZStack {
            if slot == .period {
                Text(".").font(.system(size: 21)).padding(.bottom, 1).foregroundStyle(ink)
            } else {
                idleMark(ink: slot == .wave ? theme.hint.mix(with: theme.background, amount: p) : ink)
                    .offset(y: p * 22)
                    .opacity(Double(1 - p))
                recordingMark(ink: slot == .stop ? stopInk : ink, progress: p)
                    .offset(y: (1 - p) * -36)
                    .opacity(Double(p))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func idleMark(ink: Color) -> some View {
        switch slot {
        case .cancel:
            Text(model.numbers ? "ABC" : "123").font(.system(size: 16)).padding(.bottom, 1).foregroundStyle(ink)
        case .time:
            ZStack {
                Smiley().stroke(ink, style: StrokeStyle(lineWidth: 1.56, lineCap: .round, lineJoin: .round))
                SmileyEyes().fill(ink)
            }
            .frame(width: 22, height: 22)
        case .wave:
            Text(model.language.spaceLabel.uppercased())
                .font(.system(size: 13, weight: .medium))
                .tracking(13 * 0.36)
                .padding(.leading, 13 * 0.36)
                .foregroundStyle(ink)
        case .stop:
            // The bars fill the key, so the dot lands on the key's corner, not on the icon.
            ZStack(alignment: .topTrailing) {
                KeyboardOperatorMark(ink: ink)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ServerDot(color: model.serverReachable && model.state != .error ? theme.teal : theme.delete)
                    .padding(.top, KeyboardMetrics.dotTop).padding(.trailing, KeyboardMetrics.dotTrailing)
            }
        case .period:
            EmptyView()
        }
    }

    @ViewBuilder private func recordingMark(ink: Color, progress p: CGFloat) -> some View {
        switch slot {
        case .cancel:
            StrokeMark(lines: [(6, 6, 18, 18), (18, 6, 6, 18)])
                .stroke(ink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                .frame(width: 22, height: 22)
        case .time:
            // Tight frames, so the gap is the spacing and the pair stays in the middle of the key.
            VStack(spacing: 5) {
                Image(systemName: model.paused ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 16, height: 15)
                Text(model.state == .transcribing ? "…" : clock(model.elapsed))
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .minimumScaleFactor(0.8)
                    .lineLimit(1)
                    .frame(height: 11)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(ink)
        case .wave:
            // The display link only exists once the swipe has started. At rest the label is enough.
            if p > 0.001 {
                Waveform(model: model, color: ink)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
            }
        case .stop:
            StopMark().fill(ink).frame(width: 22, height: 22)
        case .period:
            EmptyView()
        }
    }
}

extension Color {
    /// Straight mix. The mock uses oklab; sRGB is close enough for a 100 ms fade and costs nothing.
    func mix(with other: Color, amount: CGFloat) -> Color {
        let t = min(1, max(0, amount))
        if t <= 0 { return self }
        if t >= 1 { return other }
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        guard UIColor(self).getRed(&ar, green: &ag, blue: &ab, alpha: &aa),
              UIColor(other).getRed(&br, green: &bg, blue: &bb, alpha: &ba) else { return t < 0.5 ? self : other }
        return Color(.sRGB, red: Double(ar + (br - ar) * t), green: Double(ag + (bg - ag) * t),
                     blue: Double(ab + (bb - ab) * t), opacity: Double(aa + (ba - aa) * t))
    }
}

/// The Operator server's dot: teal when it answers, red when not; a plain dot.
private struct ServerDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 5, height: 5)
    }
}

/// A short message (3 s) over the strip: no connection, Full Access, an app error.
private struct NoticePill: View {
    let text: String
    let theme: KeyboardTheme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: text.localizedCaseInsensitiveContains("connection") ? "wifi.slash" : "exclamationmark.circle")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(theme.record)
            Text(text).font(.system(size: 15)).lineLimit(1)
        }
        .foregroundStyle(theme.text)
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(Capsule().fill(theme.key))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("notice")
    }
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return "\(s / 60):" + String(format: "%02d", s % 60)
}

/// Generated from branding/operator.svg, shared with the app and extension icon.
private struct KeyboardOperatorMark: View {
    let ink: Color

    var body: some View {
        Image("OperatorMark")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(ink)
            // The source image has transparent padding around the five bars.
            .frame(width: 25.6, height: 25.6)
            .accessibilityHidden(true)
    }
}

/// A stroke icon in a 24 pt box (the mock's Icons.tsx), drawn at whatever size it is given.
private struct StrokeMark: Shape {
    var lines: [(CGFloat, CGFloat, CGFloat, CGFloat)]
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        var path = Path()
        for (x0, y0, x1, y1) in lines {
            path.move(to: CGPoint(x: rect.minX + x0 * s, y: rect.minY + y0 * s))
            path.addLine(to: CGPoint(x: rect.minX + x1 * s, y: rect.minY + y1 * s))
        }
        return path
    }
}

/// The stop square: a filled rounded rect, 14×14 with 3.5 pt corners in the 24 pt box.
private struct StopMark: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        return Path(roundedRect: CGRect(x: rect.minX + 5 * s, y: rect.minY + 5 * s, width: 14 * s, height: 14 * s), cornerRadius: 3.5 * s)
    }
}

/// The emoji key's face (Icons.tsx Smiley): a circle, a smile, two filled eyes.
private struct Smiley: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        var path = Path()
        path.addEllipse(in: CGRect(x: rect.minX + 3 * s, y: rect.minY + 3 * s, width: 18 * s, height: 18 * s))
        path.move(to: CGPoint(x: rect.minX + 8.2 * s, y: rect.minY + 14.2 * s))
        path.addQuadCurve(to: CGPoint(x: rect.minX + 15.8 * s, y: rect.minY + 14.2 * s),
                          control: CGPoint(x: rect.minX + 12 * s, y: rect.minY + 18.2 * s))
        return path
    }
}

private struct SmileyEyes: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        var path = Path()
        path.addEllipse(in: CGRect(x: rect.minX + 7.9 * s, y: rect.minY + 8.7 * s, width: 2.2 * s, height: 2.2 * s))
        path.addEllipse(in: CGRect(x: rect.minX + 13.9 * s, y: rect.minY + 8.7 * s, width: 2.2 * s, height: 2.2 * s))
        return path
    }
}

// MARK: Strip

/// Above the keys: suggestions while typing, including while recording (the record bar is the
/// bottom row); Undo and Save as note for 6 seconds after a dictation.
private struct StripView: View {
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme

    var body: some View {
        Group {
            if model.showActions {
                HStack(spacing: 18) {
                    Button(action: model.undo) { Label("Undo", systemImage: "arrow.uturn.backward") }
                    Rectangle().fill(theme.divider).frame(width: 1, height: 18)
                    Button(action: model.saveNote) {
                        Label(model.noteSaved ? "Saved" : "Save as note", systemImage: model.noteSaved ? "checkmark" : "doc.text")
                    }
                    .disabled(model.noteSaved)
                }
                .font(.system(size: 15))
            } else if model.strip.typed == nil && model.strip.words.isEmpty && model.strip.emojis.isEmpty {
                Color.clear  // nothing to suggest: no bar, no dividers (the space stays, so apps do not jump)
            } else {
                suggestions
            }
        }
        .foregroundStyle(theme.text)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var suggestions: some View {
        let typed = model.strip.typed
        let emojis = model.strip.emojis
        // With emojis (messaging apps): the word as typed, one suggestion, then three emojis, as on
        // Apple's keyboard; otherwise three word slots.
        let slots: [(String, Bool)] = (typed.map { [("\u{201C}\($0)\u{201D}", true)] } ?? [])
            + model.strip.words.prefix(emojis.isEmpty ? 3 : 1).map { ($0, false) }
        let wordSlots = emojis.isEmpty ? 3 : 2
        return HStack(spacing: 0) {
            ForEach(0..<wordSlots, id: \.self) { index in
                if index > 0 { Rectangle().fill(theme.divider).frame(width: 1, height: 24) }
                let slot = index < slots.count ? slots[index] : nil
                Button {
                    guard let slot else { return }
                    model.choose(slot.1 ? (typed ?? "") : slot.0, isTyped: slot.1)
                } label: {
                    Text(slot?.0 ?? "")
                        .font(.system(size: 17, weight: index == 1 ? .medium : .regular))
                        .opacity(index == 1 ? 1 : 0.85)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle().inset(by: -10))
                }
                .disabled(slot == nil)
                .accessibilityIdentifier("suggestion-\(index)")
            }
            ForEach(Array(emojis.enumerated()), id: \.offset) { index, emoji in
                Rectangle().fill(theme.divider).frame(width: 1, height: 24)
                Button { model.chooseEmoji(emoji) } label: {
                    Text(emoji).font(.system(size: 21))  // Apple's: about 20 pt tall
                        .frame(width: 52)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle().inset(by: -10))
                }
                .accessibilityIdentifier("emoji-\(index)")
            }
        }
        .padding(.horizontal, 10)
    }
}

/// The emoji key's view: sections scroll sideways over a bar with ABC, the
/// categories and delete. A tap types the emoji and leaves the view open. The emoji come from
/// EmojiCatalog (all of Unicode's); the category at the left edge is the active one, as on iOS.
private struct EmojiPanel: View {
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme
    @State private var active = "recent"
    @State private var jump: EmojiGrid.Jump?

    var body: some View {
        VStack(spacing: 0) {
            EmojiGrid(sections: [EmojiGridView.Section(id: "recent", label: "Frequently Used", emoji: model.recentEmoji)] + EmojiCatalog.sections,
                      hint: theme.hint, jump: jump,
                      pick: { model.insertEmoji($0) },
                      active: { active = $0 })
                .frame(height: EmojiGridView.Style.grid.height)
            bar
                .frame(height: 42)
        }
        .frame(height: KeyboardLayout.height)
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Button { model.setEmoji(false) } label: {
                Text("ABC").font(.system(size: 15, weight: .medium)).foregroundStyle(theme.text)
                    .frame(width: 52, height: 34)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(theme.key))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("emoji-abc")
            HStack {
                category("recent", "clock", "Frequently Used")
                ForEach(EmojiCatalog.categories) { category in
                    self.category(category.id, category.symbol, category.label)
                }
            }
            .frame(maxWidth: .infinity)
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(theme.key)
                Image(systemName: "delete.left").font(.system(size: 17)).foregroundStyle(theme.text)
                RepeatTap(model: model)
            }
            .frame(width: 52, height: 34)
            .accessibilityElement()
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("emoji-delete")
            .accessibilityAddTraits(.isButton)
        }
        .padding(.horizontal, 5)
    }

    private func category(_ id: String, _ symbol: String, _ label: String) -> some View {
        Button {
            active = id
            jump = EmojiGrid.Jump(id: id, count: (jump?.count ?? 0) + 1)
        } label: {
            Image(systemName: symbol).font(.system(size: 15))
                .foregroundStyle(active == id ? theme.text : theme.hint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active == id ? theme.key : .clear))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("emoji-category-\(id)")
    }
}

/// The emoji view's search field, in the strip's place (as Apple's). A tap
/// brings the letters back to type the query; the X returns to the grid.
private struct EmojiSearchBar: View {
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme

    var body: some View {
        let query = model.emojiQuery
        let cursor = min(model.emojiQueryCursor, query.count)
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(theme.hint)
            HStack(spacing: 0) {
                if !model.emojiSearching || query.isEmpty {
                    if model.emojiSearching { caret }
                    Text("Search emoji").foregroundStyle(theme.hint)
                } else {
                    Text(String(query.prefix(cursor)))
                    caret
                    Text(String(query.dropFirst(cursor)))
                }
            }
            .font(.system(size: 17))
            .foregroundStyle(theme.text)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.emojiSearching {
                Button(action: model.closeEmojiSearch) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.background)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(theme.text.opacity(0.6)))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close search")
                .accessibilityIdentifier("emoji-search-close")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, model.emojiSearching ? 1 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Capsule().fill(theme.key.opacity(0.7)))
        .contentShape(Capsule())
        .onTapGesture { model.openEmojiSearch() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("emoji-search")
    }

    /// The caret does not blink: no animation in the keyboard runs longer than 100 ms.
    private var caret: some View {
        RoundedRectangle(cornerRadius: 1).fill(theme.text).frame(width: 2, height: 20)
    }
}

/// The results above the letters while searching: Frequently Used before anything is typed.
private struct EmojiResultsRow: View {
    @ObservedObject var model: KeyboardModel
    let theme: KeyboardTheme

    var body: some View {
        if model.emojiResults.isEmpty {
            Text("No emoji for \u{201C}\(model.emojiQuery.trimmingCharacters(in: .whitespaces))\u{201D}")
                .font(.system(size: 15))
                .foregroundStyle(theme.hint)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.leading, 14)
                .accessibilityIdentifier("emoji-no-results")
        } else {
            // The grid's own drawing: results come and go with every letter, and the system's emoji
            // font would keep each one's bitmap (EmojiInk).
            EmojiGrid(style: .results, sections: [EmojiGridView.Section(id: "results", label: "", emoji: model.emojiResults)],
                      hint: theme.hint, pick: { model.insertEmoji($0) })
                // A new query starts at its first result.
                .id(model.emojiQuery)
        }
    }
}

/// Delete in the emoji bar: a tap deletes one, a hold repeats, as the delete key does.
private struct RepeatTap: UIViewRepresentable {
    let model: KeyboardModel

    func makeUIView(context: Context) -> RepeatTapView {
        let view = RepeatTapView()
        view.model = model
        return view
    }

    func updateUIView(_ view: RepeatTapView, context: Context) { view.model = model }
}

private final class RepeatTapView: UIView {
    weak var model: KeyboardModel?
    private let hold = HeldDeleteTimer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0, alpha: 0.012)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        model.tapped()
        hold.start(model)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { hold.stop() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { hold.stop() }

    /// The emoji view closed under the finger: no touch end follows.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { hold.stop() }
    }
}
