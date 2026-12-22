// A line-for-line TypeScript port of the iOS Live Activity publisher, from nckrtl/operator
// branch candidate/island-final-b27 at 7403896 (= candidate/island-pulse-b26, "package Pulse
// motion as build 26"), ios/App/RecordingLive.swift, ios/Shared/RecordingAttributes.swift
// (LoudnessWindows) and ios/Shared/VoiceBarPath.swift. Talking motion only: Pulse (build 26)
// and Measured (build 21, LiveMotion) are not ported.
//
// Times are seconds of one monotonic clock ("uptime"); the page feeds the audio clock.

export const VoiceMotion = { count: 19, width: 2.5, gap: 2.5, maxHeight: 29.5 } as const;
/** `ContentState.bars` stores heights in eighths of a point. */
export const barHeightScale = 8;

// MARK: LoudnessWindows (RecordingAttributes.swift)

/** The recorder's 25 ms RMS windows on a fixed dB scale (-48 dBFS -> 0, -12 dBFS -> 100). */
export class LoudnessWindows {
  static readonly window = 0.025;
  /** Three seconds of windows. */
  static readonly capacity = 120;
  static readonly floorDB = -48;
  static readonly fullDB = -12;
  static readonly scale = 100;
  /** Audio older than this is silence (LoudnessEnvelope.staleAfter). */
  static readonly staleAfter = 0.3;

  static value(rms: number): number {
    if (!Number.isFinite(rms) || rms <= 0) return 0;
    const db = 20 * Math.log10(rms);
    const v = (db - this.floorDB) / (this.fullDB - this.floorDB);
    return Math.round(Math.min(1, Math.max(0, v)) * this.scale);
  }

  values: number[] = new Array(LoudnessWindows.capacity).fill(0);
  newestEnd: number | null = null;
  heardEnd: number | null = null;
  private origin: number | null = null;
  private newestIndex = -1;

  private index(end: number): number {
    return Math.round((end - (this.origin ?? end)) / LoudnessWindows.window);
  }

  /** Moves the newest window to `index`, filling skipped windows with the floor. */
  private advance(target: number) {
    if (target <= this.newestIndex) return;
    const steps = this.newestIndex < 0 ? LoudnessWindows.capacity : target - this.newestIndex;
    if (steps >= LoudnessWindows.capacity) {
      this.values = new Array(LoudnessWindows.capacity).fill(0);
    } else {
      this.values.splice(0, steps);
      for (let i = 0; i < steps; i++) this.values.push(0);
    }
    this.newestIndex = target;
  }

  add(end: number, rms: number) {
    if (this.origin === null) this.origin = end;
    const i = this.index(end);
    this.advance(i);
    const back = this.newestIndex - i;
    if (back < 0 || back >= LoudnessWindows.capacity) return;
    const slot = LoudnessWindows.capacity - 1 - back;
    this.values[slot] = Math.max(this.values[slot], LoudnessWindows.value(rms));
    this.newestEnd = this.origin + this.newestIndex * LoudnessWindows.window;
    this.heardEnd = Math.max(this.heardEnd ?? end, end);
  }

  /** Audio older than `staleAfter` is silence: the windows up to `now - 0.1 s` fall to the floor. */
  expireStale(now: number) {
    if (this.origin === null || this.heardEnd === null || now - this.heardEnd <= LoudnessWindows.staleAfter) return;
    this.advance(this.index(now - 0.1));
    this.newestEnd = this.origin + this.newestIndex * LoudnessWindows.window;
  }

  clear() { this.values = new Array(LoudnessWindows.capacity).fill(0); }

  /** The newest `count` windows, oldest first. */
  newest(count: number, back = 0): number[] {
    const end = this.values.length - back;
    return this.values.slice(Math.max(0, end - count), end);
  }
}

// MARK: TalkingTuning knobs (RecordingLive.swift)

export type Knob = { key: string; swift: string; title: string; detail: string; min: number; max: number; step: number; fallback: number; unit: string };
const knob = (key: string, swift: string, title: string, detail: string, min: number, max: number, step: number, fallback: number, unit: string): Knob =>
  ({ key, swift, title, detail, min, max, step, fallback, unit });

/** The iOS knobs: same keys, titles, ranges, steps and fallbacks as `TalkingTuning` (build 26).
 *  `swift` is the constant name the final RecordingLive.swift (`enum Talking`) bakes in. */
export const KNOBS = {
  glideMs: knob("island.glideMs", "glideMs", "Glide duration", "0 = the update interval", 0, 500, 50, 0, " ms"),
  durationMultiplier: knob("island.durationMultiplier", "glideIntervals", "Duration multiplier", "Move length as a share of the interval (WidgetKit caps moves at 2 s)", 0.5, 3, 0.25, 1.5, " ×"),
  stiffness: knob("island.stiffness", "stiffness", "Spring stiffness", "Spring curve", 80, 400, 20, 180, ""),
  damping: knob("island.damping", "damping", "Spring damping", "Ratio; below 1 overshoots and wobbles", 0.2, 1, 0.05, 0.4, ""),
  extraBounce: knob("island.extraBounce", "extraBounce", "Extra bounce", "Bouncy curve", 0.3, 0.7, 0.05, 0.5, ""),
  oscillations: knob("island.oscillations", "oscillations", "Oscillations", "Oscillate curve: trips to the new height; odd ends on it", 1, 3, 2, 3, ""),
  staggerMs: knob("island.staggerMs", "staggerMs", "Bar stagger", "Delay per bar from the first (or the centre)", 0, 40, 2, 12, " ms"),
  speechDB: knob("island.speechDB", "speechDB", "Speech threshold", "Louder than this counts as speech", -60, -30, 1, -48, " dB"),
  loudDB: knob("island.loudDB", "loudDB", "Loud level", "Full height at this loudness", -30, -6, 1, -12, " dB"),
  levels: knob("island.levels", "levels", "Intensity levels", "Steps between the threshold and loud", 2, 6, 1, 4, ""),
  amplitude1: knob("island.amp1", "amplitude1", "Amplitude at level 1", "Share of the pill height", 10, 60, 5, 35, " %"),
  contrast: knob("island.contrast", "contrast", "Bar contrast", "How far neighbouring bars differ", 0, 1, 0.05, 0.6, ""),
  change: knob("island.change", "change", "Change per update", "How different each new shape is", 0, 1, 0.05, 0.8, ""),
  minChange: knob("island.minChange", "minChange", "Minimum change", "Every update differs at least this much", 0, 1, 0.05, 0.5, ""),
  measured: knob("island.measured", "measured", "Measured influence", "How much the real loudness modulates the shape", 0, 100, 5, 15, " %"),
  centre: knob("island.centre", "centre", "Centre weight", "How strongly the centre stays tallest", 0, 1, 0.05, 0.7, ""),
  release: knob("island.release", "release", "Release", "Updates the bars take to fall to dots", 0, 2, 1, 0, " updates"),
  refreshEvery: knob("island.refreshEvery", "slowAfter", "Slow after", "Updates per activity before the interval doubles (and quadruples at 2N)", 100, 600, 50, 200, " updates"),
  // Engine source (LiveMotion / Liveliness levers, build 21).
  engineGain: knob("island.engineGain", "engineGain", "Input gain", "Multiplies the dB-scaled 0…1 loudness before the engine", 0.5, 4, 0.1, 1.5, " ×"),
  engineContrast: knob("island.engineContrast", "engineContrast", "Contrast exponent", "Expansion around 0.5: above 1 pushes quiet down and loud up", 0.5, 2.5, 0.1, 1.6, ""),
  engineRelease: knob("island.engineRelease", "engineRelease", "Release multiplier", "Times VoiceMotion's release rates [9, 18, 12, 23]", 1, 5, 0.1, 2.5, " ×"),
  engineAttack: knob("island.engineAttack", "engineAttack", "Attack multiplier", "Times VoiceMotion's attack rates [42, 19, 32, 24]", 0.5, 3, 0.1, 1, " ×"),
  enginePeakMs: knob("island.enginePeakMs", "enginePeakMs", "Peak window", "Each bar's maximum over this window at publish time", 0, 200, 20, 120, " ms"),
  engineSwing: knob("island.engineSwing", "engineSwing", "Max swing per update", "A bar's move since its last target is clamped to this share of the bar range, unless the loudness moved more than 6 dB", 10, 100, 5, 45, " %"),
  engineEdge: knob("island.engineEdge", "engineEdge", "Edge lift", "Engine profile = edge + (1 − edge) × sin(i·π/18)^1.3, so the outer bars are not nearly flat (the reference keeps the Mac taper, 0.12)", 0, 0.6, 0.05, 0.3, ""),
  compactSpan: knob("island.compactSpan", "compactSpan", "Compact span", "The 5 compact/minimal bars sample the central span of the 19 (centre ± span/2); the lock pill keeps the full span", 0.4, 1, 0.05, 0.7, ""),
  engineReversal: knob("island.engineReversal", "engineReversal", "Reversal damping", "A move opposite to the last one, after the last one already reversed, is scaled by this", 0, 1, 0.05, 0.6, ""),
  // Simulator only: the Pluck curve (no iOS knob yet).
  pluckAttackMs: knob("sim.pluckAttackMs", "pluckAttackMs", "Pluck attack", "Rise to the target, ease-out", 20, 200, 10, 60, " ms"),
  pluckReleaseMs: knob("sim.pluckReleaseMs", "pluckReleaseMs", "Pluck release", "Fall toward the rest height, ease-in", 50, 600, 10, 220, " ms"),
  pluckRest: knob("sim.pluckRest", "pluckRest", "Pluck rest", "Where the fall ends, as a share of the target above the dot", 0, 100, 5, 35, " %"),
} as const;
export type KnobName = keyof typeof KNOBS;
export const KNOB_ORDER: KnobName[] = ["glideMs", "durationMultiplier", "stiffness", "damping", "extraBounce", "oscillations", "staggerMs",
  "pluckAttackMs", "pluckReleaseMs", "pluckRest",
  "engineGain", "engineContrast", "engineRelease", "engineAttack", "enginePeakMs", "engineSwing", "engineReversal", "engineEdge", "compactSpan",
  "speechDB", "loudDB", "levels", "amplitude1", "contrast", "change", "minChange", "measured", "centre", "release", "refreshEvery"];

export const GLIDE_CURVES = ["linear", "ease", "spring", "bouncy", "oscillate", "pluck"] as const;
/** Bar delay: from the centre outward, from the first bar, or VoiceMotion's delay taps × 40 ms. */
export const STAGGER_MODES = ["centre", "first", "engine"] as const;
export type StaggerMode = typeof STAGGER_MODES[number];
export type GlideCurve = typeof GLIDE_CURVES[number];
export const RATES = [1, 2, 3, 4, 5, 6, 8] as const;
/** How the widget's `repeatCount(2n, autoreverses: true)` is read: 2n legs (ends where it started,
 *  then snaps to the target) or 2n − 1 legs (an odd count ends on the target). Unverified against
 *  SwiftUI; the page uses 2n − 1, which matches what the phone shows. */
export const MOTION_SOURCES = ["talking", "engine"] as const;
export type MotionSource = typeof MOTION_SOURCES[number];
export const LIVELINESS = ["calm", "normal", "lively"] as const;
/** Talking shape generator: data (each bar follows its own loudness tap) or the b26 flip. */
export const TALKING_SHAPES = ["data", "flip"] as const;
export type TalkingShapeKind = typeof TALKING_SHAPES[number];
export type Liveliness = typeof LIVELINESS[number];
export const OSCILLATE_LEGS = ["2n-1", "2n"] as const;
export type OscillateLegs = typeof OSCILLATE_LEGS[number];

/** Every setting the publisher and the widget read: the knobs, the curve, the rate and the toggles. */
export type Settings = Record<KnobName, number> & {
  rate: number;
  glideCurve: GlideCurve;
  staggerMode: StaggerMode;
  curveVariety: boolean;
  adaptiveLevel: boolean;
  slowAfter: boolean;
  oscillateLegs: OscillateLegs;
  /** Talking (build 23, the seeded shape) or Engine (build 21 Measured: VoiceMotion's state at publish time). */
  motionSource: MotionSource;
  talkingShape: TalkingShapeKind;
  /** Engine: loudness below the speech threshold is 0 before the engine. */
  engineFloorCut: boolean;
  /** Engine: every bar uses the same attack (30) and release (12 × multiplier) instead of
   *  VoiceMotion's rates by bar % 4, which let release-23 bars drop far more between 4 Hz
   *  samples than release-9 bars; the delay taps and gains stay for character. */
  engineUniform: boolean;
  /** Per bar and per update, timing from the data: one leg for big jumps, duration by the jump,
   *  VoiceMotion's delays, and a seeded phase jitter, so no two updates share a beat. */
  irregularMotion: boolean;
};

/** `TalkingTuning.reset()` + the toggle fallbacks of build 26. */
export function defaultSettings(): Settings {
  const s: Record<string, number> = {};
  for (const name of KNOB_ORDER) s[name] = KNOBS[name].fallback;
  return { ...(s as Record<KnobName, number>), rate: 4, glideCurve: "spring", staggerMode: "centre", curveVariety: true, adaptiveLevel: true, slowAfter: false, oscillateLegs: "2n-1",
    motionSource: "engine", talkingShape: "data", engineFloorCut: true, engineUniform: true, irregularMotion: false };
}

export const PRESETS = ["Pick 1", "Calm", "Talking", "Wild", "b27", "Mac A", "Mac B", "Mac C", "Mac D"] as const;
export type PresetName = typeof PRESETS[number];
/** One line per preset, for the page. */
export const PRESET_NOTES: Record<PresetName, string> = {
  Calm: "iOS preset: Talking shape, Ease, gentler change and contrast, 8 ms stagger.",
  Talking: "iOS preset (build 26): Engine shape, Oscillate ×3, 16 ms stagger from the centre.",
  b27: "The constants the uncommitted b27 build bakes in: Talking shape (b26 flip), Oscillate ×3, 16 ms stagger, slow after 300.",
  Wild: "iOS preset: Talking shape, Spring 220 / 0.3, 24 ms stagger, 2× duration, maximal change.",
  "Mac A": "Engine shape (gain 1.5, contrast 1.6, release 2.5×, peak 120 ms, uniform bar dynamics, swing ≤ 45 %, reversal damping 0.6) + engine delays + Pluck (60 ms attack, 220 ms release to 35 %) + irregular timing.",
  "Mac B": "Engine shape (gain 1.5, contrast 1.6, release 2.5×, peak 120 ms, uniform bar dynamics, swing ≤ 45 %, reversal damping 0.6) + engine delays + Spring tuned to the pluck fit (stiffness 400, ratio 0.2, clamped to 0.3 in motion) + irregular timing.",
  "Mac C": "Engine shape + engine delays + Oscillate with one leg (a plain ease to each target) + irregular timing.",
  "Pick 1": "The chosen settings: Engine (gain 1.5, contrast 1.6, release 5×, peak 120, swing 100 %, reversal 1.0, uniform, floor cut, edge lift 0.15, compact span 0.9) + Oscillate ×3, 2n − 1 legs, 16 ms stagger from the centre, glide 350 ms × 3.0, variety on, irregular off.",
  "Mac D": "Talking shape (data-driven) + engine delays + Spring 180 / 0.4 + irregular timing: the graded shape with the engine's rhythm.",
};

/** `TalkingTuning.apply(preset:)`: Calm, Talking and Wild set every knob, the curve and the toggles. */
export function presetSettings(preset: PresetName, base?: Settings): Settings {
  const s: Settings = { ...(base ?? defaultSettings()),
    glideMs: 0, durationMultiplier: 1.5, stiffness: 180, damping: 0.4, extraBounce: 0.5, oscillations: 3, staggerMs: 16,
    speechDB: -48, loudDB: -12, levels: 4, amplitude1: 40, contrast: 0.7, change: 0.8, minChange: 0.5, measured: 30, centre: 0.7,
    release: 1, refreshEvery: 200, glideCurve: "oscillate", staggerMode: "centre", curveVariety: true, adaptiveLevel: true, oscillateLegs: "2n-1",
    motionSource: "engine", talkingShape: "data" };
  if (preset === "Calm") {
    s.glideCurve = "ease"; s.staggerMs = 8; s.change = 0.5; s.minChange = 0.3; s.contrast = 0.5;
  } else if (preset === "Wild") {
    s.glideCurve = "spring"; s.stiffness = 220; s.damping = 0.3; s.staggerMs = 24; s.durationMultiplier = 2;
    s.change = 1.0; s.minChange = 0.7; s.contrast = 0.9;
  } else if (preset === "b27") {
    return b27Settings();
  } else if (preset === "Pick 1") {
    Object.assign(s, {
      motionSource: "engine", engineGain: 1.5, engineContrast: 1.6, engineRelease: 5.0, engineAttack: 1.0, enginePeakMs: 120, engineSwing: 100,
      engineReversal: 1.0, engineUniform: true, engineFloorCut: true, engineEdge: 0.15, compactSpan: 0.9, adaptiveLevel: true, slowAfter: true, refreshEvery: 300,
      glideCurve: "oscillate", oscillateLegs: "2n-1", oscillations: 3, staggerMode: "centre", staggerMs: 16, irregularMotion: false, curveVariety: true,
      glideMs: 350, durationMultiplier: 3.0,
      speechDB: -48, loudDB: -12, levels: 4, amplitude1: 40, contrast: 0.7, change: 0.8, minChange: 0.5, measured: 30, centre: 0.75, release: 1,
    } satisfies Partial<Settings>);
  } else if (preset.startsWith("Mac")) {
    // The Mac candidates: the engine's own shape and rhythm, timing from the data.
    s.motionSource = "engine"; s.engineGain = 1.5; s.engineContrast = 1.6; s.engineRelease = 2.5; s.engineAttack = 1; s.enginePeakMs = 120; s.engineFloorCut = true; s.engineUniform = true; s.engineSwing = 45; s.engineReversal = 0.6;
    s.staggerMode = "engine"; s.irregularMotion = true; s.refreshEvery = 300; s.slowAfter = true;
    if (preset === "Mac A") { s.glideCurve = "pluck"; }
    else if (preset === "Mac B") { s.glideCurve = "spring"; const fit = fitSpringToPluck(s.pluckAttackMs / 1000, s.pluckReleaseMs / 1000, s.pluckRest / 100); s.stiffness = fit.stiffness; s.damping = fit.damping; }
    else if (preset === "Mac C") { s.glideCurve = "oscillate"; s.oscillations = 1; }
    else { s.motionSource = "talking"; s.glideCurve = "spring"; s.stiffness = 180; s.damping = 0.4; }
  }
  return s;
}

/** The b27 constants (the uncommitted b27 work bakes the Talking preset in, with "Slow after"
 *  always on at 300); the Talking shape is the b26 flip, as in that build. */
export function b27Settings(): Settings {
  return { ...presetSettings("Talking"), refreshEvery: 300, slowAfter: true, motionSource: "talking", talkingShape: "flip" };
}

/** The page's defaults: the chosen settings ("Pick 1"). What loads, what Reset returns to. */
export function finalSettings(): Settings {
  return presetSettings("Pick 1");
}

/** `TalkingTuning` as the publisher reads it (seconds, fractions, integers). */
export type Tuning = {
  glide: number; speechDB: number; loudDB: number; levels: number; amplitude1: number; contrast: number; change: number;
  measured: number; centre: number; release: number; minChange: number; durationMultiplier: number; stiffness: number;
  damping: number; extraBounce: number; oscillations: number; stagger: number; refreshEvery: number;
  pluckAttack: number; pluckRelease: number; pluckRest: number;
  engineGain: number; engineContrast: number; engineRelease: number; engineAttack: number; enginePeakTicks: number;
  engineSwing: number; engineReversal: number; engineEdge: number; compactSpan: number;
};
export function tuning(s: Settings): Tuning {
  const clamp = (name: KnobName) => Math.min(KNOBS[name].max, Math.max(KNOBS[name].min, s[name]));
  return {
    glide: clamp("glideMs") / 1000, speechDB: clamp("speechDB"), loudDB: clamp("loudDB"), levels: Math.trunc(clamp("levels")),
    amplitude1: clamp("amplitude1") / 100, contrast: clamp("contrast"), change: clamp("change"), measured: clamp("measured") / 100,
    centre: clamp("centre"), release: Math.trunc(clamp("release")), minChange: clamp("minChange"),
    durationMultiplier: clamp("durationMultiplier"), stiffness: clamp("stiffness"), damping: clamp("damping"),
    extraBounce: clamp("extraBounce"), oscillations: Math.trunc(clamp("oscillations")), stagger: clamp("staggerMs") / 1000,
    refreshEvery: clamp("refreshEvery"),
    pluckAttack: clamp("pluckAttackMs") / 1000, pluckRelease: clamp("pluckReleaseMs") / 1000, pluckRest: clamp("pluckRest") / 100,
    engineGain: clamp("engineGain"), engineContrast: clamp("engineContrast"), engineRelease: clamp("engineRelease"), engineAttack: clamp("engineAttack"),
    enginePeakTicks: Math.round(clamp("enginePeakMs") / 20), engineSwing: clamp("engineSwing") / 100, engineReversal: clamp("engineReversal"),
    engineEdge: clamp("engineEdge"), compactSpan: clamp("compactSpan"),
  };
}

// MARK: TalkingShape (RecordingLive.swift)

const MASK64 = (1n << 64n) - 1n;

/** Talking mode's shapes: a seeded (SplitMix64) jagged sequence; see RecordingLive.swift. */
export class TalkingShape {
  private state: bigint;
  private previous: number[] = new Array(VoiceMotion.count).fill(0.3);
  private lastShape: number[] | null = null;
  private releaseStep = 0;

  static readonly floor: number[] = new Array(VoiceMotion.count).fill(VoiceMotion.width);

  constructor(seed: bigint) { this.state = (seed | 1n) & MASK64; }

  /** The loudness window value (0...100 on -48...-12 dBFS) as dBFS. */
  static decibels(value: number): number {
    return LoudnessWindows.floorDB + value / LoudnessWindows.scale * (LoudnessWindows.fullDB - LoudnessWindows.floorDB);
  }

  /** Speech level 0 (silent) to `tuning.levels` (loud) from the newest loudness windows. */
  static level(loudness: number[], t: Tuning): number {
    const loudest = loudness.length ? Math.max(...loudness) : 0;
    // Deviation from Swift: a window at the floor (value 0, -48 dBFS) is silence. In
    // RecordingLive.swift `db >= speechDB` with the default threshold of -48 grades silence as
    // level 1, so the bars never rest; that guard wants `db > speechDB` (found 2026-10-26).
    if (loudest === 0) return 0;
    const db = TalkingShape.decibels(loudest);
    if (db < t.speechDB) return 0;
    const span = Math.max(1, t.loudDB - t.speechDB);
    const fraction = Math.min(1, (db - t.speechDB) / span);
    return Math.min(t.levels, 1 + Math.trunc(fraction * (t.levels - 1)));
  }

  private random(): number {
    // SplitMix64, exactly as Swift's &+ and &* wrap.
    this.state = (this.state + 0x9E3779B97F4A7C15n) & MASK64;
    let z = this.state;
    z = ((z ^ (z >> 30n)) * 0xBF58476D1CE4E5B9n) & MASK64;
    z = ((z ^ (z >> 27n)) * 0x94D049BB133111EBn) & MASK64;
    z ^= z >> 31n;
    return Number(z >> 11n) / 2 ** 53;
  }

  /** The next bar heights in points for `level` (0 = silent) and the loudness peak 0...100. */
  next(level: number, peak: number, t: Tuning): number[] {
    const n = VoiceMotion.count;
    if (level <= 0) {
      // Silence: fall to dots over `release` updates.
      const last = this.lastShape;
      if (last === null || this.releaseStep >= t.release) { this.lastShape = null; return TalkingShape.floor.slice(); }
      this.releaseStep += 1;
      const keep = 1 - this.releaseStep / (t.release + 1);
      return last.map((h) => VoiceMotion.width + (h - VoiceMotion.width) * keep);
    }
    this.releaseStep = 0;
    let values: number[] = new Array(n).fill(0);
    const minimumGap = 0.5 * t.contrast;
    for (let i = 0; i < n; i++) {
      // The other side of the previous value: low (0.08...0.42) after high, high (0.6...1) after low.
      const flipped = this.previous[i] > 0.5 ? 0.08 + 0.34 * this.random() : 0.6 + 0.4 * this.random();
      let v = this.previous[i] + (flipped - this.previous[i]) * t.change;
      if (i > 0 && Math.abs(v - values[i - 1]) < minimumGap) {
        v = values[i - 1] > 0.5 ? Math.max(0.05, values[i - 1] - minimumGap) : Math.min(1, values[i - 1] + minimumGap);
      }
      values[i] = v;
    }
    // Minimum change: push every bar further when the new shape is too close to the last.
    const distance = values.reduce((sum, v, i) => sum + Math.abs(v - this.previous[i]), 0) / n;
    if (distance < t.minChange && distance > 0.001) {
      const scale = t.minChange / distance;
      values = values.map((v, i) => Math.min(1, Math.max(0.05, this.previous[i] + (v - this.previous[i]) * scale)));
    }
    this.previous = values;
    const amplitude = t.levels > 1 ? t.amplitude1 + (1 - t.amplitude1) * (level - 1) / (t.levels - 1) : 1;
    const modulation = 1 + t.measured * (peak / 100 - 0.5) * 2;
    const shape = values.map((v, i) => {
      const taper = (1 - t.centre) + t.centre * Math.pow(Math.sin(i * Math.PI / 18), 0.8);
      return VoiceMotion.width + taper * amplitude * modulation * v * (VoiceMotion.maxHeight - VoiceMotion.width);
    });
    this.lastShape = shape;
    return shape;
  }
}

/** The Talking shape without the forced flip: every bar's value follows the loudness of its own
 *  delay tap (VoiceMotion's delays, 25 ms windows: 0.3 × newest + 0.7 × delayed), so the direction
 *  and size of each move come from the change in that bar's loudness since the last publish. A
 *  seeded per-bar texture of ±contrast/2 keeps the row jagged but still. `change` is the share of
 *  the gap closed per update; "minimum change" amplifies the data-driven moves (at most ×4),
 *  never inverts them, so a steady voice drifts a little and does not alternate. */
export class DataShape {
  private static readonly delays = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
  private state: bigint;
  private texture: number[];
  private values: number[] = new Array(VoiceMotion.count).fill(0.3);
  private lastShape: number[] | null = null;
  private releaseStep = 0;

  constructor(seed: bigint) {
    this.state = (seed | 1n) & MASK64;
    this.texture = Array.from({ length: VoiceMotion.count }, () => this.random() - 0.5);
  }

  private random(): number {
    this.state = (this.state + 0x9E3779B97F4A7C15n) & MASK64;
    let z = this.state;
    z = ((z ^ (z >> 30n)) * 0xBF58476D1CE4E5B9n) & MASK64;
    z = ((z ^ (z >> 27n)) * 0x94D049BB133111EBn) & MASK64;
    z ^= z >> 31n;
    return Number(z >> 11n) / 2 ** 53;
  }

  /** The next bar heights for `level` (0 = silent), the loudness peak 0...100 and the newest
   *  windows (oldest first, 0...100). */
  next(level: number, peak: number, loudness: number[], t: Tuning): number[] {
    const n = VoiceMotion.count;
    if (level <= 0) {
      const last = this.lastShape;
      if (last === null || this.releaseStep >= t.release) { this.lastShape = null; return TalkingShape.floor.slice(); }
      this.releaseStep += 1;
      const keep = 1 - this.releaseStep / (t.release + 1);
      return last.map((h) => VoiceMotion.width + (h - VoiceMotion.width) * keep);
    }
    this.releaseStep = 0;
    const value = (back: number) => (back < loudness.length ? loudness[loudness.length - 1 - back] / LoudnessWindows.scale : 0);
    // Each bar's own loudness, plus its texture, is where it wants to be.
    const wanted = this.values.map((_, i) => Math.min(1, Math.max(0.05, 0.3 * value(0) + 0.7 * value(DataShape.delays[i]) + this.texture[i] * t.contrast)));
    let moves = wanted.map((w, i) => (w - this.values[i]) * t.change);
    const distance = moves.reduce((sum, m) => sum + Math.abs(m), 0) / n;
    if (distance < t.minChange && distance > 0.001) moves = moves.map((m) => m * Math.min(4, t.minChange / distance));
    this.values = this.values.map((v, i) => Math.min(1, Math.max(0.05, v + moves[i])));
    const amplitude = t.levels > 1 ? t.amplitude1 + (1 - t.amplitude1) * (level - 1) / (t.levels - 1) : 1;
    const modulation = 1 + t.measured * (peak / 100 - 0.5) * 2;
    const shape = this.values.map((v, i) => {
      const taper = (1 - t.centre) + t.centre * Math.pow(Math.sin(i * Math.PI / 18), 0.8);
      return VoiceMotion.width + taper * amplitude * modulation * v * (VoiceMotion.maxHeight - VoiceMotion.width);
    });
    this.lastShape = shape;
    return shape;
  }
}

// MARK: LiveMotion (RecordingLive.swift, build 21 "Measured")

/** Liveliness (Swift): gain × pow(v, contrast) and a release multiplier; here the levers are
 *  explicit knobs (`engineGain`, `engineContrast`, `engineRelease`, `engineAttack`), and the
 *  contrast expands around 0.5 (quiet down, loud up) instead of pow(v, c) around 1. */
export type EngineParams = { gain: number; contrast: number; release: number; attack: number; peakTicks: number; floorCut: number | null; uniform: boolean; edge: number };
export const LIVELINESS_VALUES: Record<Liveliness, { contrast: number; gain: number; release: number }> = {
  calm: { contrast: 1.0, gain: 1.0, release: 1.5 },
  normal: { contrast: 1.4, gain: 1.15, release: 2.5 },
  lively: { contrast: 1.8, gain: 1.3, release: 3.5 },
};
/** Expansion around 0.5 with exponent `c`: below 0.5 → 0.5 × (2v)^c, above → 1 − 0.5 × (2(1 − v))^c. */
export const expand = (v: number, c: number) => (v < 0.5 ? 0.5 * Math.pow(2 * v, c) : 1 - 0.5 * Math.pow(2 * (1 - v), c));

/** VoiceMotion's 19-bar taper, gains and delays driven by the real 25 ms loudness on the fixed dB
 *  scale, stepped every 20 ms; a snapshot takes each bar's highest point over the last 120 ms.
 *  Bands are not available here, so every bar reads the broadband loudness (bandMix share = 1). */
export class LiveMotion {
  static readonly peakTicks = 6;
  private static readonly delays = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
  private static readonly gains = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72];
  private static readonly attack = [42, 19, 32, 24];
  private static readonly release = [9, 18, 12, 23];
  private levels = new Array(VoiceMotion.count).fill(0);
  private recent: number[][] = [];
  private previous: number | null = null;
  /** The last stepped heights, and the peak-held snapshot. */
  heights: number[] = TalkingShape_floor();
  peaks: number[] = TalkingShape_floor();

  /** One 20 ms step. `loudness`: the newest 25 ms windows, oldest first, 0...100. `floorCut`: a
   *  window value at or below it is 0 (the speech threshold on the 0...100 scale), or null. */
  step(now: number, loudness: number[], p: EngineParams): void {
    const dt = Math.max(0, Math.min(0.1, now - (this.previous ?? now)));
    this.previous = now;
    const value = (back: number) => {
      if (back >= loudness.length) return 0;
      const raw = loudness[loudness.length - 1 - back];
      if (p.floorCut !== null && raw <= p.floorCut) return 0;
      const v = Math.min(1, p.gain * raw / LoudnessWindows.scale);
      return expand(v, p.contrast);
    };
    this.heights = this.levels.map((_, i) => {
      const target = value(0) * 0.3 + value(LiveMotion.delays[i]) * 0.7;
      const rate = target > this.levels[i] ? (p.uniform ? 30 : LiveMotion.attack[i % 4]) * p.attack : (p.uniform ? 12 : LiveMotion.release[i % 4]) * p.release;
      this.levels[i] += (target - this.levels[i]) * (1 - Math.exp(-dt * rate));
      const profile = p.edge + (1 - p.edge) * Math.pow(Math.sin(i * Math.PI / 18), 1.3);
      return VoiceMotion.width + profile * LiveMotion.gains[i] * (VoiceMotion.maxHeight - VoiceMotion.width) * this.levels[i];
    });
    this.recent.push(this.heights);
    const keep = Math.max(1, p.peakTicks);
    if (this.recent.length > keep) this.recent.splice(0, this.recent.length - keep);
    this.peaks = this.heights.map((_, i) => Math.max(...this.recent.map((h) => h[i])));
  }
}
const TalkingShape_floor = () => new Array(VoiceMotion.count).fill(VoiceMotion.width) as number[];

// MARK: ContentState and the publisher (RecordingLive.sync / content / submit)

/** `RecordingAttributes.ContentState`, the fields the widget draws. */
export type ContentState = {
  paused: boolean;
  elapsed: number;
  level: number;
  /** 19 heights in eighths of a point, or null while paused. */
  bars: number[] | null;
  heightAnimation: number;
  glide: GlideCurve;
  springStiffness: number;
  springDamping: number;
  extraBounce: number;
  oscillations: number;
  oscillateLegs: OscillateLegs;
  stagger: number;
  staggerMode: StaggerMode;
  curveVariety: boolean;
  /** Pluck: rise in `pluckAttack` s, fall over `pluckRelease` s to `pluckRest` of the target above the dot. */
  pluckAttack: number;
  pluckRelease: number;
  pluckRest: number;
  /** The share of the 19 bars (centre ± span/2) the 5 compact/minimal bars sample. */
  compactSpan: number;
  irregular: boolean;
  /** Updates sent so far: seeds the irregular timing's per-update jitter. */
  sequence: number;
};

const sameBars = (a: number[] | null, b: number[] | null) =>
  a === b || (a !== null && b !== null && a.length === b.length && a.every((v, i) => v === b[i]));

export type PublishEvent = { state: ContentState; now: number; speech: number; peak: number; control: boolean };

/** The publisher: `RecordingLive` without ActivityKit. Call `ingest` with measured windows and
 *  `sync` every 20 ms (the app's meter tick); `onSubmit` gets every state that goes out. */
export class Publisher {
  static readonly burst = 10;
  static readonly controlHold = 1;

  settings: Settings;
  windows = new LoudnessWindows();
  /** Engine source: the bars stepped every 20 ms (`RecordingLive.sample`). */
  motion = new LiveMotion();
  talking: TalkingShape;
  data: DataShape;
  /** Engine source: the last published targets per bar, the sign of the last two moves, and the
   *  loudness peak (dB) of the last publish, for the swing clamp and the reversal damping. */
  private lastTargets: number[] | null = null;
  private lastDir: number[] = new Array(VoiceMotion.count).fill(0);
  private prevDir: number[] = new Array(VoiceMotion.count).fill(0);
  private lastPeakDb: number | null = null;
  talkingLevels: number[] = [];
  recentPeaks: number[] = [];
  lastPush = -Infinity;
  lastPaused: boolean | null = null;
  lastSubmitted: ContentState | null = null;
  holdUntil = -Infinity;
  budget = Publisher.burst;
  budgetAt: number | null = null;
  activitySent = 0;
  /** Diagnostics for the page. */
  publishedCount = 0;
  skippedSame = 0;
  skippedInterval = 0;
  budgetWaitCount = 0;
  lastSpeech = 0;
  lastPeak = 0;
  onSubmit: ((event: PublishEvent) => void) | null = null;

  constructor(settings: Settings, seed = BigInt(Math.floor(Date.now()))) {
    this.settings = settings;
    this.talking = new TalkingShape(seed);
    this.data = new DataShape(seed);
  }

  get publishInterval(): number { return 1 / this.settings.rate; }
  get sustainedRate(): number { return 1 / this.publishInterval; }

  /** The publish interval, doubled after N updates and quadrupled after 2N with "Slow after N" on. */
  get effectiveInterval(): number {
    const base = this.publishInterval;
    if (!this.settings.slowAfter) return base;
    const n = Math.trunc(tuning(this.settings).refreshEvery);
    if (this.activitySent >= 2 * n) return base * 4;
    if (this.activitySent >= n) return base * 2;
    return base;
  }

  /** Settings → Reseed: a new pattern sequence from now on. */
  reseed(seed = BigInt(Math.floor(Date.now()))) { this.talking = new TalkingShape(seed); this.data = new DataShape(seed); }

  /** Real 25 ms loudness windows from the recorder, every tick. */
  ingest(measured: { end: number; rms: number }[], paused: boolean, now: number) {
    if (paused) { this.windows.clear(); return; }
    for (const w of measured) this.windows.add(w.end, w.rms);
    this.windows.expireStale(now);
  }

  /** `RecordingLive.sample`: the Engine bars step every 20 ms with the newest windows. */
  step(now: number, paused: boolean) {
    if (paused) { this.motion = new LiveMotion(); return; }
    const t = tuning(this.settings);
    const floorCut = this.settings.engineFloorCut ? Math.round((t.speechDB - LoudnessWindows.floorDB) / (LoudnessWindows.fullDB - LoudnessWindows.floorDB) * LoudnessWindows.scale) : null;
    this.motion.step(now, this.windows.newest(8), { gain: t.engineGain, contrast: t.engineContrast, release: t.engineRelease, attack: t.engineAttack, peakTicks: t.enginePeakTicks, floorCut, uniform: this.settings.engineUniform, edge: t.engineEdge });
  }

  private content(paused: boolean, elapsed: number, level: number): ContentState {
    const t = tuning(this.settings);
    let snapshot: number[] = TalkingShape.floor.slice();
    let loudness: number[] = [];
    if (!paused) {
      // Talking: grade the last 200 ms, then a lively shape while speaking, dots in silence.
      loudness = this.windows.newest(8);
      const peak = loudness.length ? Math.max(...loudness) : 0;
      let speech = TalkingShape.level(loudness, t);
      if (speech > 0) {
        // Adaptive level: grade against the range of the current speech (last ~3 s).
        const db = TalkingShape.decibels(peak);
        this.recentPeaks.push(db);
        if (this.recentPeaks.length > 12) this.recentPeaks.shift();
        if (this.settings.adaptiveLevel && this.recentPeaks.length >= 3) {
          const low = Math.min(...this.recentPeaks), high = Math.max(...this.recentPeaks);
          if (high - low >= 3) {
            const fraction = (db - low) / (high - low);
            speech = Math.min(t.levels, 1 + Math.round(fraction * (t.levels - 1)));
          }
        }
      }
      this.talkingLevels.push(speech);
      if (this.talkingLevels.length > 40) this.talkingLevels.shift();
      this.lastSpeech = speech;
      this.lastPeak = peak;
      snapshot = this.settings.motionSource === "engine"
        ? this.tame(this.motion.peaks.slice(), TalkingShape.decibels(peak), t)
        : this.settings.talkingShape === "data" ? this.data.next(speech, peak, loudness, t)
        : this.talking.next(speech, peak, t);
    }
    return {
      paused, elapsed, level,
      bars: paused ? null : snapshot.map((h) => Math.min(255, Math.max(0, Math.round(h * barHeightScale)))),
      heightAnimation: Math.min(2, (t.glide > 0 ? t.glide : this.publishInterval) * t.durationMultiplier),
      glide: this.settings.glideCurve,
      springStiffness: t.stiffness,
      springDamping: t.damping,
      extraBounce: t.extraBounce,
      oscillations: t.oscillations,
      oscillateLegs: this.settings.oscillateLegs,
      stagger: t.stagger,
      staggerMode: this.settings.staggerMode,
      curveVariety: this.settings.curveVariety,
      pluckAttack: t.pluckAttack,
      pluckRelease: t.pluckRelease,
      pluckRest: t.pluckRest,
      compactSpan: t.compactSpan,
      irregular: this.settings.irregularMotion,
      sequence: this.publishedCount,
    };
  }

  /** Engine source: limits each bar's move since its last published target to `engineSwing` of
   *  the bar range (a loudness change over 6 dB since the last publish allows the full move),
   *  and scales a move that reverses direction right after a reversal by `engineReversal`. */
  private tame(raw: number[], peakDb: number, t: Tuning): number[] {
    const range = VoiceMotion.maxHeight - VoiceMotion.width;
    const loud = this.lastPeakDb !== null && Math.abs(peakDb - this.lastPeakDb) > 6;
    this.lastPeakDb = peakDb;
    const previous = this.lastTargets ?? TalkingShape.floor;
    const targets = raw.map((h, i) => {
      let move = h - previous[i];
      if (!loud) move = Math.max(-t.engineSwing * range, Math.min(t.engineSwing * range, move));
      const dir = Math.sign(move);
      const reversedBefore = this.lastDir[i] !== 0 && this.prevDir[i] !== 0 && this.lastDir[i] === -this.prevDir[i];
      if (reversedBefore && dir !== 0 && dir === -this.lastDir[i]) move *= t.engineReversal;
      if (dir !== 0) { this.prevDir[i] = this.lastDir[i]; this.lastDir[i] = dir; }
      return previous[i] + move;
    });
    this.lastTargets = targets;
    return targets;
  }

  /** `RecordingLive.sync(recording: true, ...)`. Returns the state when one went out. */
  sync(paused: boolean, elapsed: number, now: number, level = 0): ContentState | null {
    this.budget = Math.min(Publisher.burst, this.budget + (now - (this.budgetAt ?? now)) * this.sustainedRate);
    this.budgetAt = now;
    const controlChanged = this.lastPaused !== paused;
    if (!controlChanged) {
      // A snapshot goes out at once after silence (speech onset), then at most one per interval.
      if (now < this.holdUntil || now - this.lastPush < this.effectiveInterval - 0.0001) { this.skippedInterval += 1; return null; }
    } else {
      if (this.lastPaused !== null) this.windows.clear();
      this.holdUntil = now + Publisher.controlHold;
    }
    const state = this.content(paused, elapsed, paused ? 0 : level);
    if (this.lastSubmitted !== null) {
      const previous = this.lastSubmitted;
      // Only measured change goes out: when every bar is at the floor, nothing moves.
      if (!(previous.paused !== paused || !sameBars(previous.bars, state.bars))) { this.skippedSame += 1; return null; }
      // Controls always go out; meter snapshots wait for the budget.
      if (!(controlChanged || this.budget >= 1)) { this.budgetWaitCount += 1; return null; }
      this.budget = Math.max(0, this.budget - 1);
      this.submit(state, now, controlChanged);
      return state;
    }
    // Activity.request: the first state.
    this.lastPush = now;
    this.lastPaused = paused;
    this.holdUntil = now + Publisher.controlHold;
    this.lastSubmitted = state;
    this.publishedCount += 1;
    this.activitySent = 1;
    this.onSubmit?.({ state, now, speech: this.lastSpeech, peak: this.lastPeak, control: true });
    return state;
  }

  private submit(state: ContentState, now: number, control: boolean) {
    this.lastPush = now;
    this.lastPaused = state.paused;
    this.lastSubmitted = state;
    this.publishedCount += 1;
    this.activitySent += 1;
    this.onSubmit?.({ state, now, speech: this.lastSpeech, peak: this.lastPeak, control });
  }

  /** `reset()`: the activity ended. */
  reset() {
    this.windows = new LoudnessWindows();
    this.motion = new LiveMotion();
    this.lastTargets = null;
    this.lastDir.fill(0);
    this.prevDir.fill(0);
    this.lastPeakDb = null;
    this.talking = new TalkingShape(BigInt(Math.floor(Date.now())));
    this.data = new DataShape(BigInt(Math.floor(Date.now())));
    this.talkingLevels = [];
    this.recentPeaks = [];
    this.lastPaused = null;
    this.lastSubmitted = null;
    this.holdUntil = -Infinity;
    this.lastPush = -Infinity;
    this.budget = Publisher.burst;
    this.budgetAt = null;
    this.activitySent = 0;
    this.lastSpeech = 0;
    this.lastPeak = 0;
  }
}

// MARK: Bar geometry (RecordingWidget.swift BarRow, VoiceBarPath.swift)

export type BarRow = { count: number; width: number; gap: number; scale: number };

/** The app's footer bars (2.5 pt wide, 2.5 pt gaps) in the opaque grey pill, as many as fit. */
export const pillRow = (count: number): BarRow => ({ count, width: VoiceMotion.width, gap: VoiceMotion.gap, scale: 1 });
/** Five bars in the Dynamic Island (black), the centre at most `height` tall. */
export const islandRow = (height: number): BarRow => ({ count: 5, width: height * 0.091, gap: height * 0.14875, scale: height / VoiceMotion.maxHeight });
export const rowWidth = (row: BarRow) => row.count * row.width + (row.count - 1) * row.gap;
export const rowHeight = (row: BarRow) => VoiceMotion.maxHeight * row.scale;

/** `VoiceBarPath.count(in:)`: slim bars that fit the padded width. */
export const barCount = (width: number) => Math.max(1, Math.trunc((Math.max(0, width) + VoiceMotion.gap) / (VoiceMotion.width + VoiceMotion.gap)));

/** `VoiceBarPath.sample`: the 19 heights resampled to `count` bars, over the central `span`
 *  of them (1 = all, as in Swift), with linear interpolation between neighbours. */
export function sample(values: number[], index: number, count: number, span = 1): number {
  if (values.length === 0) return VoiceMotion.width;
  const centre = (values.length - 1) / 2;
  const position = count > 1 ? centre + (index / (count - 1) - 0.5) * span * (values.length - 1) : centre;
  const lower = Math.trunc(position);
  const upper = Math.min(lower + 1, values.length - 1);
  return values[lower] + (values[upper] - values[lower]) * (position - lower);
}

/** `BarRow.heights`: one snapshot (eighths of a point) as this row's bar heights in points. */
export function rowHeights(row: BarRow, bars: number[] | null, paused: boolean, span = 1): number[] {
  const frame = paused ? [] : bars ?? [];
  if (frame.length !== VoiceMotion.count) return new Array(row.count).fill(row.width);
  const values = frame.map((v) => v / barHeightScale);
  return Array.from({ length: row.count }, (_, i) => Math.max(row.width, sample(values, i, row.count, span) * row.scale));
}

// MARK: Curves shared by the motion and the Swift export

/** CSS cubic-bezier easing (Newton iteration on x). */
export function cubicBezier(x1: number, y1: number, x2: number, y2: number): (u: number) => number {
  const ax = 1 - 3 * x2 + 3 * x1, bx = 3 * x2 - 6 * x1, cx = 3 * x1;
  const ay = 1 - 3 * y2 + 3 * y1, by = 3 * y2 - 6 * y1, cy = 3 * y1;
  const sampleX = (t: number) => ((ax * t + bx) * t + cx) * t;
  const sampleY = (t: number) => ((ay * t + by) * t + cy) * t;
  const slopeX = (t: number) => (3 * ax * t + 2 * bx) * t + cx;
  return (x: number) => {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    let t = x;
    for (let i = 0; i < 8; i++) {
      const dx = sampleX(t) - x;
      if (Math.abs(dx) < 1e-6) break;
      const d = slopeX(t);
      if (Math.abs(d) < 1e-6) break;
      t -= dx / d;
    }
    return sampleY(Math.min(1, Math.max(0, t)));
  };
}
export const easeInOut = cubicBezier(0.42, 0, 0.58, 1);
export const easeOut = cubicBezier(0, 0, 0.58, 1);
export const easeIn = cubicBezier(0.42, 0, 1, 1);

/** The Pluck curve as a fraction of the move (0 = where the bar was, 1 = the target) at `t`
 *  seconds: ease-out to 1 in `attack`, then ease-in down to `rest` over `release`. */
export function pluck(t: number, attack: number, release: number, rest: number): number {
  if (t <= attack) return easeOut(t / attack);
  return 1 - (1 - rest) * easeIn(Math.min(1, (t - attack) / release));
}

/** The unit-mass spring (stiffness, damping ratio) from 0 toward 1 whose shape, normalised to
 *  its peak, is closest to the Pluck curve over its length: the nearest curve iOS honours
 *  (`interpolatingSpring`). Returns the fit and its RMS error (0...1 of the move). */
export function fitSpringToPluck(attack: number, release: number, rest: number): { stiffness: number; damping: number; error: number } {
  const length = attack + release;
  const h = 0.002;
  const steps = Math.ceil(length / h);
  const wanted = Array.from({ length: steps }, (_, i) => pluck(i * h, attack, release, rest));
  let best = { stiffness: 180, damping: 0.4, error: Infinity };
  for (let stiffness = 80; stiffness <= 400; stiffness += 10) {
    for (let damping = 0.2; damping <= 1.0001; damping += 0.02) {
      const c = 2 * damping * Math.sqrt(stiffness);
      let x = 0, v = 0, peak = 0;
      const got: number[] = [];
      for (let i = 0; i < steps; i++) {
        got.push(x);
        peak = Math.max(peak, x);
        const a = -stiffness * (x - 1) - c * v;
        v += a * h;
        x += v * h;
      }
      if (peak <= 0) continue;
      let sum = 0;
      for (let i = 0; i < steps; i++) sum += (got[i] / peak - wanted[i]) ** 2;
      const error = Math.sqrt(sum / steps);
      if (error < best.error) best = { stiffness, damping: Math.round(damping * 100) / 100, error };
    }
  }
  return best;
}
