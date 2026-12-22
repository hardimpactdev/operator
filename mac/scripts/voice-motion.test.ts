import { afterEach, beforeEach, expect, test } from "bun:test";
import { animateVoiceBars, BAR_COUNT, MAX_HEIGHT, pushSample, VoiceMotion, type Samples } from "../src/voiceMotion";

const originals = {
  document: globalThis.document,
  performance: globalThis.performance,
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
let now = 0;
let nextFrame: FrameRequestCallback | undefined;

beforeEach(() => {
  now = 0;
  nextFrame = undefined;
  Object.assign(globalThis, {
    document: { hidden: false, addEventListener() {}, removeEventListener() {} },
    performance: { now: () => now },
    requestAnimationFrame: (callback: FrameRequestCallback) => { nextFrame = callback; return 1; },
    cancelAnimationFrame: () => { nextFrame = undefined; },
  });
});
afterEach(() => Object.assign(globalThis, originals));

function waveform(phase: "recording" | "processing" = "recording") {
  const samples: Samples = { current: Array(5).fill(0), bands: [] };
  const heights = Array<number>(BAR_COUNT).fill(0);
  const opacities = Array<string>(BAR_COUNT).fill("");
  const bars = heights.map((_, i) => ({ style: {
    setProperty(_name: string, value: string) { heights[i] = Number(value) * MAX_HEIGHT; },
    set opacity(value: string) { opacities[i] = value; },
  } }) as HTMLElement);
  const stop = animateVoiceBars(bars, phase, samples);
  const step = (level: number, bands?: number[], ms = 20) => {
    pushSample(samples, level, bands);
    now += ms;
    const frame = nextFrame!;
    nextFrame = undefined;
    frame(now);
    return [...heights];
  };
  return { step, stop, heights, opacities };
}

test("speech stays centered whether the voice is bass-heavy or treble-heavy", () => {
  const render = (band: number) => {
    const motion = waveform();
    const bands = Array(BAR_COUNT).fill(0);
    bands[band] = 0.12;
    for (let i = 0; i < 30; i++) motion.step(0.12, bands);
    const heights = [...motion.heights];
    motion.stop();
    return heights;
  };
  const bass = render(0), treble = render(BAR_COUNT - 1);
  expect(bass).toEqual(treble);
  expect(bass[9]).toBeGreaterThan(25);
  expect(Math.max(bass[0], bass[18])).toBeLessThan(6);
  expect(Math.max(...bass.slice(0, 9))).toBeGreaterThan(20);
  expect(Math.max(...bass.slice(10))).toBeGreaterThan(20);
});

test("responds within the 40 ms smoothing sample and settles back to dots in silence", () => {
  const motion = waveform();
  motion.step(0);
  expect(Math.max(...motion.step(0.12, undefined, 40))).toBeGreaterThan(5);
  for (let i = 0; i < 30; i++) motion.step(0.12);
  for (let i = 0; i < 80; i++) motion.step(0);
  for (const height of motion.heights) expect(height).toBeCloseTo(2.5, 2);
  motion.stop();
  expect(nextFrame).toBeUndefined();
});

test("20 ms meter jitter cannot bypass the iPhone's held sample", () => {
  const render = (jitter: boolean) => {
    const motion = new VoiceMotion();
    return Array.from({ length: 61 }, (_, i) => motion.step(i * 0.02, [],
      jitter && i % 2 ? 0 : 0.035, "recording"));
  };
  expect(render(true)).toEqual(render(false));
});

test("a band-only input drives the same silhouette as its broadband level", () => {
  const render = (level: number, bands?: number[]) => {
    const motion = waveform();
    for (let i = 0; i < 30; i++) motion.step(level, bands);
    motion.stop();
    return [...motion.heights];
  };
  const bands = Array(BAR_COUNT).fill(0);
  bands[2] = 0.12;
  expect(render(0, bands)).toEqual(render(0.12));
});

test("processing keeps every bar a dot while brightness sweeps", () => {
  const motion = waveform("processing");
  motion.step(0.12);
  const before = [...motion.opacities];
  motion.step(0.12, undefined, 300);
  expect(motion.opacities).not.toEqual(before);
  for (const height of motion.heights) expect(height).toBeCloseTo(2.5, 2);
  motion.stop();
});
