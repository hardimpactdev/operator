// The Mac overlay's waveform motion (voiceMotion.ts, copied from mac/src/voiceMotion.ts) for any
// number of bars, so the keyboard's space bar can fill its width: the same bar size, gap, attack and
// release rates, delays and gains (repeated), a taper over the whole row, and the same dots sweep
// while writing.
import { MAX_HEIGHT, type Samples } from "./voiceMotion";

const DELAYS = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
const GAINS = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72];
const DOT = 2.5;

/** Bars that fit `width` points at the Mac's 2.5 pt bar and 2.5 pt gap. */
export const barsFor = (width: number) => Math.max(5, Math.floor((width + 2.5) / 5));

export function animateWideBars(bars: (HTMLElement | null)[], phase: "recording" | "processing", samples: Samples) {
  const n = bars.length;
  const profile = (i: number) => 0.12 + 0.88 * Math.sin((i * Math.PI) / (n - 1)) ** 1.3;
  const levels = Array<number>(n).fill(0);
  let frame = 0;
  let previous = performance.now();
  const started = previous;
  const animate = (now: number) => {
    const dt = Math.min(0.1, (now - previous) / 1000);
    previous = now;
    const sweep = ((((now - started) / 1000) % 1.1) / 1.1) * (n + 9) - 5;  // as on the Mac, scaled to n
    bars.forEach((bar, i) => {
      if (!bar) return;
      const target = samples.current[0] * 0.3 + samples.current[DELAYS[i % DELAYS.length]] * 0.7;
      const speed = target > levels[i] ? [42, 19, 32, 24][i % 4] : [9, 18, 12, 23][i % 4];
      levels[i] += (target - levels[i]) * (1 - Math.exp(-dt * speed));
      const energy = Math.min(27, Math.max(0, levels[i] - 0.008) ** 0.55 * 140);
      const scale = (phase === "recording" ? DOT + profile(i) * GAINS[i % GAINS.length] * energy : DOT) / MAX_HEIGHT;
      const opacity = phase === "recording" ? 0.92 : 0.2 + 0.72 * Math.exp(-(((i - sweep) / 2.1) ** 2) / 2);
      bar.style.setProperty("--s", scale.toFixed(4));
      bar.style.opacity = opacity.toFixed(3);
    });
    frame = requestAnimationFrame(animate);
  };
  frame = requestAnimationFrame(animate);
  return () => cancelAnimationFrame(frame);
}
