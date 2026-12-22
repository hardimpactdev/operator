/** The recording waveform shared by the overlay pill and the main window's status card,
 *  so both move identically. Like iPhone, voice loudness drives a centered, tapered shape;
 *  frequency bands must not shift that shape toward the bass or treble end. */
export const BAR_COUNT = 19;
const delays = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
const gains = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72];
/** Tapers the edges so the centre bars are tallest, at rest and while recording. */
const profile = (i: number) => 0.12 + 0.88 * Math.sin(i * Math.PI / 18) ** 1.3;
/** Height of the tallest bar at scale 1: the 2.5-point dot plus the full energy (27).
 *  Bars are laid out at this height (times the view's scale) and shrunk with
 *  `transform: scaleY(var(--s))`, so a frame never needs a layout pass. The stylesheets
 *  derive the rounded ends from `--s` so the scaled bars keep their shape. */
export const MAX_HEIGHT = 29.5;
const DOT = 2.5;

export type VoicePhase = "recording" | "processing" | "idle";
export type Samples = { current: number[]; bands: number[] };

/** Keep the latest meter input; VoiceMotion samples it at the iPhone's cadence. */
export function pushSample(samples: Samples, level: number, bands?: number[]) {
  samples.current.unshift(level);
  samples.current.length = 5;
  samples.bands = bands && bands.length === BAR_COUNT ? bands : [];
}

/** Still silhouette for a resting indicator: the same bar gains and taper at a moderate level,
 *  as a fraction of the full bar height (`--s`). */
export function restingScale(i: number) {
  return (DOT + profile(i) * gains[i] * 16) / MAX_HEIGHT;
}

export type MotionPhase = "recording" | "processing" | "paused";
export type VoiceBar = { height: number; opacity: number };

/** Port of ios/Shared/VoiceMotion.swift. The cross-platform parity check compiles
 *  that actual Swift source and compares every bar on every frame against this engine. */
export class VoiceMotion {
  private levels = Array<number>(BAR_COUNT).fill(0);
  private history = Array<number>(5).fill(0);
  private sampledAt: number | undefined;
  private previous: number | undefined;
  private started = 0;
  private phase: MotionPhase | undefined;

  step(now: number, bands: number[], level: number, phase: MotionPhase): VoiceBar[] {
    if (phase !== this.phase) {
      this.phase = phase;
      this.levels.fill(0);
      this.history.fill(0);
      this.sampledAt = undefined;
      this.previous = now;
      this.started = now;
    }
    const dt = Math.max(0, Math.min(0.1, now - (this.previous ?? now)));
    this.previous = now;
    if (this.sampledAt === undefined || now - this.sampledAt >= 0.04 - 0.000001) {
      const sample = level > 0 ? level : Math.max(0, ...bands.filter(Number.isFinite));
      this.history.unshift(Number.isFinite(sample) ? Math.max(0, sample) : 0);
      this.history.pop();
      this.sampledAt = now;
    }
    const sweep = ((now - this.started) % 1.1) / 1.1 * 28 - 5;
    return this.levels.map((value, i) => {
      // Both terms use the held 40 ms sample, including the undelayed contribution.
      const target = this.history[0] * 0.3 + this.history[delays[i]] * 0.7;
      const rate = target > value ? [42, 19, 32, 24][i % 4] : [9, 18, 12, 23][i % 4];
      this.levels[i] += (target - value) * (1 - Math.exp(-dt * rate));
      const energy = Math.min(27, Math.max(0, this.levels[i] - 0.008) ** 0.55 * 140);
      return {
        height: phase === "recording" ? DOT + profile(i) * gains[i] * energy : DOT,
        opacity: phase === "processing" ? 0.2 + 0.72 * Math.exp(-(((i - sweep) / 2.1) ** 2) / 2) : 0.92,
      };
    });
  }

  resume(now: number) { this.previous = now; }
}

/** Recording: iPhone's per-bar delay, gain and attack/release, driven by voice loudness.
 *  Processing: round dots with a left-to-right brightness sweep; only opacity changes.
 *  Skips frames while the page is hidden and style writes for bars that did not change.
 *  Returns a function that stops the animation. */
export function animateVoiceBars(bars: (HTMLElement | null)[], phase: Exclude<VoicePhase, "idle">, samples: Samples) {
  const motion = new VoiceMotion();
  const shown = bars.map(() => ({ scale: -1, opacity: -1 }));
  let frame = 0;
  const animate = (now: number) => {
    frame = 0;
    if (document.hidden) return; // `resume` restarts the loop when the page shows again
    const values = motion.step(now / 1000, samples.bands, samples.current[0] ?? 0, phase);
    bars.forEach((bar, i) => {
      if (!bar) return;
      const scale = values[i].height / MAX_HEIGHT;
      const opacity = values[i].opacity;
      if (Math.abs(scale - shown[i].scale) > 0.0005) {
        bar.style.setProperty("--s", scale.toFixed(4));
        shown[i].scale = scale;
      }
      if (Math.abs(opacity - shown[i].opacity) > 0.002) {
        bar.style.opacity = opacity.toFixed(3);
        shown[i].opacity = opacity;
      }
    });
    frame = requestAnimationFrame(animate);
  };
  const resume = () => {
    if (document.hidden || frame) return;
    motion.resume(performance.now() / 1000);
    frame = requestAnimationFrame(animate);
  };
  document.addEventListener("visibilitychange", resume);
  frame = requestAnimationFrame(animate);
  return () => {
    cancelAnimationFrame(frame);
    frame = -1; // keeps `resume` from restarting a stopped animation
    document.removeEventListener("visibilitychange", resume);
  };
}
