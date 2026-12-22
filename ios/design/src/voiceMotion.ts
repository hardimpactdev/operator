// Copied from mac/src/voiceMotion.ts: the keyboard uses the Mac overlay's waveform.
/** The recording waveform shared by the overlay pill and the main window's status card,
 *  so both move identically. Levels arrive every 40 ms from the native meter. */
export const BAR_COUNT = 19;
const delays = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
const gains = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72];
/** Tapers the edges so the centre bars are tallest. */
const profile = (i: number) => 0.12 + 0.88 * Math.sin(i * Math.PI / 18) ** 1.3;
/** Height of the tallest bar at scale 1: the 2.5-point dot plus the full energy (27).
 *  Bars are laid out at this height (times the view's scale) and shrunk with
 *  `transform: scaleY(var(--s))`, so a frame never needs a layout pass. The stylesheets
 *  derive the rounded ends from `--s` so the scaled bars keep their shape. */
export const MAX_HEIGHT = 29.5;
const DOT = 2.5;

export type VoicePhase = "recording" | "processing" | "idle";
export type Samples = { current: number[] };

/** Newest level first; keeps the five most recent (200 ms), which the per-bar delays read. */
export function pushSample(samples: Samples, level: number) {
  samples.current.unshift(level);
  samples.current.length = 5;
}

/** Still silhouette for a resting indicator: the same bar gains and taper at a moderate level,
 *  as a fraction of the full bar height (`--s`). */
export function restingScale(i: number) {
  return (DOT + profile(i) * gains[i] * 16) / MAX_HEIGHT;
}

/** Recording: each bar follows recent levels with its own delay, gain and attack/release rate.
 *  Processing: round dots with a left-to-right brightness sweep; only opacity changes.
 *  Skips frames while the page is hidden and style writes for bars that did not change.
 *  Returns a function that stops the animation. */
export function animateVoiceBars(bars: (HTMLElement | null)[], phase: Exclude<VoicePhase, "idle">, samples: Samples) {
  const levels = Array<number>(BAR_COUNT).fill(0);
  const shown = bars.map(() => ({ scale: -1, opacity: -1 }));
  let frame = 0;
  let previous = performance.now();
  const started = previous;
  const animate = (now: number) => {
    frame = 0;
    if (document.hidden) return; // `resume` restarts the loop when the page shows again
    const dt = Math.min(0.1, (now - previous) / 1000);
    previous = now;
    const sweep = (((now - started) / 1000) % 1.1) / 1.1 * 28 - 5;
    bars.forEach((bar, i) => {
      if (!bar) return;
      const target = samples.current[0] * 0.3 + samples.current[delays[i]] * 0.7;
      const speed = target > levels[i] ? [42, 19, 32, 24][i % 4] : [9, 18, 12, 23][i % 4];
      levels[i] += (target - levels[i]) * (1 - Math.exp(-dt * speed));
      const energy = Math.min(27, Math.max(0, levels[i] - 0.008) ** 0.55 * 140);
      const scale = (phase === "recording" ? DOT + profile(i) * gains[i] * energy : DOT) / MAX_HEIGHT;
      const opacity = phase === "recording" ? 0.92 : 0.2 + 0.72 * Math.exp(-(((i - sweep) / 2.1) ** 2) / 2);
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
    previous = performance.now();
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
