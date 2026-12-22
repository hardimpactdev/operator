// The reference waveform: ios/Shared/VoiceMotion.swift (the Mac overlay's engine, which the
// keyboard and the app's footer step on a CADisplayLink), fed the same 25 ms loudness as the
// Island publisher. The app feeds it the gated, peak-normalised `level`; here the input is the
// loudness windows on the fixed dB scale (0...1 over -48...-12 dBFS), as the Live Activity's
// Measured mode (LiveMotion, build 21) reads them, so both sides see one signal.
import { VoiceMotion } from "./engine";

export const DELAYS = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2];
export const GAINS = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72];
export const ATTACK = [42, 19, 32, 24];
export const RELEASE = [9, 18, 12, 23];
export const profile = (i: number) => 0.12 + 0.88 * Math.pow(Math.sin(i * Math.PI / 18), 1.3);

/** `VoiceMotion.step` for the recording phase: a 40 ms sample register with per-bar delay taps,
 *  attack/release by bar % 4, energy = min(27, (level − 0.008)^0.55 × 140), the taper and gains. */
export class ReferenceMotion {
  private levels = new Array(VoiceMotion.count).fill(0);
  private samples = new Array(5).fill(0);
  private sampledAt: number | null = null;
  private previous: number | null = null;
  heights: number[] = new Array(VoiceMotion.count).fill(VoiceMotion.width);

  reset() {
    this.levels.fill(0);
    this.samples.fill(0);
    this.sampledAt = null;
    this.previous = null;
    this.heights = new Array(VoiceMotion.count).fill(VoiceMotion.width);
  }

  /** One display frame. `level` is the current loudness 0...1. */
  step(now: number, level: number): number[] {
    const dt = Math.max(0, Math.min(0.1, now - (this.previous ?? now)));
    this.previous = now;
    if (this.sampledAt === null || now - this.sampledAt >= 0.04 - 0.000001) {
      this.samples.unshift(Number.isFinite(level) ? Math.max(0, level) : 0);
      this.samples.pop();
      this.sampledAt = now;
    }
    this.heights = this.levels.map((_, i) => {
      const target = this.samples[0] * 0.3 + this.samples[DELAYS[i]] * 0.7;
      const rate = target > this.levels[i] ? ATTACK[i % 4] : RELEASE[i % 4];
      this.levels[i] += (target - this.levels[i]) * (1 - Math.exp(-dt * rate));
      const energy = Math.min(27, Math.pow(Math.max(0, this.levels[i] - 0.008), 0.55) * 140);
      return VoiceMotion.width + profile(i) * GAINS[i] * energy;
    });
    return this.heights;
  }
}

/** Pearson correlation of two equal-length series. */
function correlation(a: number[], b: number[]): number {
  const n = a.length;
  if (n < 8) return 0;
  let ma = 0, mb = 0;
  for (let i = 0; i < n; i++) { ma += a[i]; mb += b[i]; }
  ma /= n; mb /= n;
  let sab = 0, saa = 0, sbb = 0;
  for (let i = 0; i < n; i++) { const da = a[i] - ma, db = b[i] - mb; sab += da * db; saa += da * da; sbb += db * db; }
  return saa > 0 && sbb > 0 ? sab / Math.sqrt(saa * sbb) : 0;
}

/** How well `island` follows `reference` (both sampled every `step` seconds, newest last): the
 *  best correlation over lags of up to `maxLag` seconds, and that lag (positive: the Island
 *  trails the reference). */
export function similarity(reference: number[], island: number[], step: number, maxLag = 0.5): { r: number; lag: number } {
  const n = Math.min(reference.length, island.length);
  const lags = Math.round(maxLag / step);
  let best = { r: -2, lag: 0 };
  for (let lag = -lags; lag <= lags; lag++) {
    const a: number[] = [], b: number[] = [];
    for (let i = 0; i < n; i++) {
      const j = i + lag;
      if (j < 0 || j >= n) continue;
      a.push(reference[i]);
      b.push(island[j]);
    }
    const r = correlation(a, b);
    if (r > best.r) best = { r, lag: lag * step };
  }
  return best.r === -2 ? { r: 0, lag: 0 } : best;
}
