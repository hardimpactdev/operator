import assert from "node:assert/strict";
import { VoiceMotion, type MotionPhase, type VoiceBar } from "../src/voiceMotion";

type Frame = { now: number; level: number; bands: number[]; phase: MotionPhase };
const binary = process.argv[2];
let count = 0;
let maxError = 0;
// 60/120 Hz and dropped frames; include quiet speech, syllables, 20 ms chatter,
// band-only keyboard input, silence, pausing, processing and new recordings.
for (const intervals of [[1 / 60], [1 / 120], [0.016, 0.025, 0.008, 0.072, 0.2]]) {
  let now = 800.125;
  const frames: Frame[] = [];
  for (let i = 0; i < 720; i++) {
    now += intervals[i % intervals.length];
    const phase: MotionPhase = i < 400 || i >= 620 ? "recording" : i < 480 ? "paused" : "processing";
    const syllable = i % 87 < 23 ? 0 : 0.011 + 0.045 * (0.5 + 0.5 * Math.sin(i * 1.9));
    const level = Math.fround(syllable);
    const bandOnly = i >= 200 && i < 300;
    const bands = Array<number>(19).fill(0);
    if (bandOnly) bands[i % bands.length] = level;
    frames.push({ now, phase, level: bandOnly ? 0 : level, bands });
  }
  const swift = Bun.spawnSync([binary], { stdin: new TextEncoder().encode(JSON.stringify(frames)), stdout: "pipe", stderr: "pipe" });
  assert.equal(swift.exitCode, 0, swift.stderr.toString());
  const reference: VoiceBar[][] = JSON.parse(swift.stdout.toString());
  assert.equal(reference.length, frames.length);
  const motion = new VoiceMotion();
  for (let i = 0; i < frames.length; i++) {
    const frame = frames[i];
    const actual = motion.step(frame.now, frame.bands, frame.level, frame.phase);
    assert.equal(actual.length, reference[i].length);
    actual.forEach((bar, j) => {
      for (const field of ["height", "opacity"] as const) {
        const error = Math.abs(bar[field] - reference[i][j][field]);
        maxError = Math.max(maxError, error);
        assert.ok(error < 1e-9, `frame ${i}, bar ${j}, ${field}: Mac ${bar[field]}, iPhone ${reference[i][j][field]}`);
      }
    });
    count++;
  }
}
console.log(`Voice motion parity: ${count} frames match the production iPhone engine at 60/120 Hz and irregular timing (maximum error ${maxError.toExponential(2)}).`);
