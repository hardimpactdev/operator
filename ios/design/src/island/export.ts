// "Copy settings as Swift": the simulator's settings as the constants the final
// RecordingLive.swift and RecordingWidget.swift bake in.
import { fitSpringToPluck, type Settings } from "./engine";


/** The settings as the constants the final RecordingLive.swift and RecordingWidget.swift bake in. */
export function swiftSnippet(s: Settings): string {
  const f = (v: number) => (Number.isInteger(v) ? `${v}.0` : String(v));
  const legs = s.oscillateLegs;
  const fit = s.glideCurve === "pluck" ? fitSpringToPluck(s.pluckAttackMs / 1000, s.pluckReleaseMs / 1000, s.pluckRest / 100) : null;
  const delay = s.staggerMode === "engine"
    ? `Double([2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2][Int((Double(bar) / Double(max(1, row.count - 1)) * 18).rounded())]) * 0.04`
    : `${s.staggerMode === "centre" ? "abs(Double(bar) - centre)" : "Double(bar)"} * ${f(s.staggerMs / 1000)}`;
  const widget = s.glideCurve === "oscillate"
    ? `Animation.easeInOut(duration: duration / ${2 * s.oscillations}).repeatCount(${legs === "2n" ? 2 * s.oscillations : 2 * s.oscillations - 1}, autoreverses: true)`
    : s.glideCurve === "spring" ? `.interpolatingSpring(mass: 1, stiffness: ${f(s.stiffness)} * variety, damping: 2 * ${f(s.damping)} * (2 - variety) * (${f(s.stiffness)} * variety).squareRoot())`
    : s.glideCurve === "bouncy" ? `.bouncy(duration: duration, extraBounce: ${f(s.extraBounce)})`
    : s.glideCurve === "pluck" ? `.interpolatingSpring(mass: 1, stiffness: ${f(fit!.stiffness)}, damping: 2 * ${f(fit!.damping)} * (${f(fit!.stiffness)}).squareRoot())  // see the Pluck note`
    : s.glideCurve === "ease" ? `.easeInOut(duration: duration)` : `.linear(duration: duration)`;
  const pluckNote = s.glideCurve === "pluck" ? `
// Pluck (simulator only): rise to the target in ${s.pluckAttackMs} ms (ease-out), then fall to ${s.pluckRest} % of it above
// the dot over ${s.pluckReleaseMs} ms (ease-in). WidgetKit replays one Animation per value change, so a two-phase
// move needs either a second state flip (publish the rest heights ${s.pluckAttackMs} ms after the targets: costs an
// update) or a keyframe-like spring. The closest iOS-honoured curve is an interpolatingSpring whose
// normalised overshoot matches the pluck: stiffness ${fit!.stiffness}, damping ratio ${fit!.damping} (RMS error
// ${(fit!.error * 100).toFixed(0)} % of the move; the pluck's fall to ${s.pluckRest} % is deeper than any spring in the knob range settles).
` : "";
  return `// Island simulator settings (ios/design ?island), ${new Date().toISOString().slice(0, 16).replace("T", " ")}
// RecordingLive.swift
static let rate = ${s.rate}
static let glideIntervals = ${f(s.durationMultiplier)}${s.glideMs > 0 ? `  // glide duration fixed at ${s.glideMs} ms instead` : ""}
static let slowAfter = ${s.refreshEvery}${s.slowAfter ? "" : "  // \"Slow after N\" off"}
// Adaptive level: ${s.adaptiveLevel ? "on" : "off"}

enum Talking {
    static let speechDB = ${f(s.speechDB)}
    static let loudDB = ${f(s.loudDB)}
    static let levels = ${s.levels}
    static let amplitude1 = ${f(s.amplitude1 / 100)}
    static let contrast = ${f(s.contrast)}
    static let change = ${f(s.change)}
    static let minChange = ${f(s.minChange)}
    static let measured = ${f(s.measured / 100)}
    static let centre = ${f(s.centre)}
    static let release = ${s.release}
}

// Irregular motion: ${s.irregularMotion ? "on (one leg for jumps > 25 %, duration × 0.7…1.4 by the jump, engine delays, ±30 ms seeded jitter per update; the widget would compute these per bar from the published heights)" : "off"}
// Motion source: ${s.motionSource === "engine" ? `Engine (LiveMotion state at publish): value = expand(min(1, ${s.engineGain} * loudness / 100), contrast ${s.engineContrast}) [expansion around 0.5, not pow(v, c)];
//   attack rates × ${s.engineAttack}, release rates × ${s.engineRelease}, per-bar peak over ${s.enginePeakMs} ms, floor cut ${s.engineFloorCut ? "on (below speechDB → 0)" : "off"}, ${s.engineUniform ? "uniform bar dynamics (attack 30, release 12 × multiplier)" : "VoiceMotion rates by bar % 4"},
//   max swing ${s.engineSwing} % of the bar range per update unless the loudness moved > 6 dB, reversal damping ${s.engineReversal};
//   LiveMotion profile = ${s.engineEdge} + ${(1 - s.engineEdge).toFixed(2)} * pow(sin(Double(i) * .pi / 18), 1.3)  (edge lift ${s.engineEdge}; the Mac keeps 0.12 + 0.88)
//   BarRow.island: VoiceBarPath.sample over the central ${s.compactSpan} of the 19 bars: position = 9 + (Double(index) / Double(count - 1) - 0.5) * ${s.compactSpan} * 18`
    : s.talkingShape === "data" ? "Talking shape, data-driven: value[i] += (0.3 * newest + 0.7 * loudness[delays[i]] + texture[i] * contrast - value[i]) * change; minChange amplifies (<= 4x), never flips"
    : "Talking shape, b26 forced flip (beats at the publish rate)"}
${pluckNote}// RecordingWidget.swift, LiveBars.glide(bar:)  (curve: ${s.glideCurve}, bar delays: ${s.staggerMode})
let variety = ${s.curveVariety ? "1 + 0.2 * sin(Double(bar) * 2.399 + 0.7)" : "1.0"}
let duration = min(2, state.heightAnimation * variety)
let centre = Double(row.count - 1) / 2
return ${widget}
    .delay(${delay})
`;
}
