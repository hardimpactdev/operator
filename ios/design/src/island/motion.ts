// Between-update motion as the widget does it (RecordingWidget.swift `LiveBars.glide(bar:)`):
// every bar moves to its new height over the state's duration with the chosen curve, varied
// per bar by ±20 % and delayed by its distance from the centre. A new snapshot retargets a bar
// mid-flight from the height it shows at that moment, as SwiftUI does. A bar already at its
// target stops at once, so a published floor leaves nothing running.
//
// "Full" detail runs linear, ease and oscillate as WAAPI animations on `height`; spring and
// bouncy integrate a physics spring per frame (velocity carries over on retarget, as an
// interpolating spring). "Phone-like" detail drives every curve from one frame loop, quantised
// to about 30 steps a second with oscillation legs under 60 ms merged: a rough stand-in for how
// coarsely the lock screen seems to render, not a measurement.
import { easeInOut, pluck, VoiceMotion, type ContentState } from "./engine";
import { DELAYS } from "./reference";

/** SwiftUI's easeInOut, ease-out and ease-in as CSS. */
const EASE_IN_OUT = "cubic-bezier(0.42, 0, 0.58, 1)";
const EASE_OUT = "cubic-bezier(0, 0, 0.58, 1)";
const EASE_IN = "cubic-bezier(0.42, 0, 1, 1)";
const PHONE_STEP = 1 / 30;
const PHONE_MIN_LEG = 0.06;

export type MotionDetail = "full" | "phone";
export type MotionOptions = { detail: MotionDetail };

type Spring = { x: number; v: number; target: number; startAt: number; k: number; c: number };
/** A move driven from the frame loop (Phone-like detail): `fraction(t)` is where the bar is
 *  between `from` (0) and `to` (1) at `t` seconds; after `duration` it rests at `end`. */
type Move = { from: number; to: number; end: number; startAt: number; duration: number; fraction: (t: number) => number };
const linear = (u: number) => u;

/** One bar's element and its running move. */
class Bar {
  animation: Animation | null = null;
  spring: Spring | null = null;
  move: Move | null = null;
  shown: number;
  constructor(public el: HTMLElement, height: number) {
    this.shown = height;
    el.style.height = `${height}px`;
  }
  /** The height on screen right now. */
  current(): number {
    if (this.spring) return this.spring.x;
    if (this.animation) return parseFloat(getComputedStyle(this.el).height) || this.shown;
    return this.shown;
  }
  stop() {
    if (this.animation) { this.animation.onfinish = null; this.animation.cancel(); this.animation = null; }
    this.spring = null;
    this.move = null;
  }
  set(height: number) { this.shown = height; this.el.style.height = `${height}px`; }
  get running(): boolean { return this.animation !== null || this.spring !== null || this.move !== null; }
}

/** The bars of one row, moved together. */
export class MotionGroup {
  private bars: Bar[] = [];
  private frame = 0;
  private previousFrame = 0;
  options: MotionOptions = { detail: "full" };

  attach(elements: HTMLElement[], heights: number[]) {
    this.dispose();
    this.bars = elements.map((el, i) => new Bar(el, heights[i]));
  }

  dispose() {
    for (const bar of this.bars) bar.stop();
    this.bars = [];
    cancelAnimationFrame(this.frame);
    this.frame = 0;
  }

  /** Bars still moving (for the page's counters). */
  get moving(): number { return this.bars.filter((b) => b.running).length; }

  /** The heights on screen right now, in points. */
  shown(): number[] { return this.bars.map((b) => b.current()); }

  /** Every bar to its new height, with the state's curve, duration and stagger. */
  retarget(heights: number[], state: ContentState, now: number) {
    const count = this.bars.length;
    const centre = (count - 1) / 2;
    const still = state.paused;
    const phone = this.options.detail === "phone";
    // Irregular motion: one seeded phase jitter of ±30 ms per update, so updates never share a beat.
    const jitter = state.irregular ? (hash(state.sequence) - 0.5) * 0.06 : 0;
    this.bars.forEach((bar, i) => {
      const target = heights[i];
      const from = bar.current();
      const velocity = bar.spring?.v ?? 0;
      if (still || (Math.abs(target - from) < 0.01 && Math.abs(velocity) < 0.2)) {
        // Already there (a published floor after a floor): nothing is left running.
        bar.stop();
        bar.set(target);
        return;
      }
      const variety = state.curveVariety ? 1 + 0.2 * Math.sin(i * 2.399 + 0.7) : 1;
      // Irregular motion: the jump as a share of the full bar range sets the duration (big jumps
      // faster: base × 1.25 down to × 0.85, so no bar snaps far faster than its neighbours) and,
      // for Oscillate, the legs (one for a big jump).
      const jump = Math.abs(target - from) / (VoiceMotion.maxHeight - VoiceMotion.width);
      const dataScale = state.irregular ? 1.25 - 0.4 * Math.min(1, jump * 2) : 1;
      const duration = Math.min(2, state.heightAnimation * variety * dataScale);
      // Stagger: from the centre (|i − centre| × stagger), from the first bar (i × stagger), or
      // VoiceMotion's delay taps resampled to this row (delays[j] × 40 ms). Irregular motion
      // always uses the engine's delays, plus this update's jitter.
      const engineDelay = DELAYS[Math.round(i / Math.max(1, count - 1) * (DELAYS.length - 1))] * 0.04;
      const delay = Math.max(0, (state.irregular || state.staggerMode === "engine" ? engineDelay
        : (state.staggerMode === "centre" ? Math.abs(i - centre) : i) * state.stagger) + jitter);
      switch (state.glide) {
        case "spring": {
          // `springDamping` is a damping ratio: the coefficient is 2 × ratio × sqrt(stiffness × mass).
          // The effective ratio is clamped to 0.3 so the variety cannot leave a bar nearly undamped.
          const stiffness = state.springStiffness * variety;
          const ratio = Math.max(0.3, state.springDamping * (state.curveVariety ? 2 - variety : 1));
          const coefficient = 2 * ratio * Math.sqrt(stiffness);
          this.startSpring(bar, from, target, now + delay, stiffness, coefficient);
          return;
        }
        case "bouncy": {
          // `.bouncy(duration:extraBounce:)` = `.spring(duration:bounce: 0.3 + extraBounce)`:
          // stiffness (2π/duration)², damping 4π(1 − bounce)/duration for a unit mass.
          const bounce = 0.3 + state.extraBounce;
          const stiffness = (2 * Math.PI / duration) ** 2;
          const coefficient = 4 * Math.PI * (1 - bounce) / duration;
          this.startSpring(bar, from, target, now + delay, stiffness, coefficient);
          return;
        }
        case "pluck": {
          // Rise to the target in the attack, then fall toward the rest height in the release:
          // one update behaves like the engine's attack and release between samples.
          const rest = VoiceMotion.width + (target - VoiceMotion.width) * state.pluckRest;
          const attack = state.pluckAttack, release = state.pluckRelease;
          if (phone) {
            this.startMove(bar, from, target, rest, now + delay, attack + release, (t) => pluck(t, attack, release, state.pluckRest));
          } else {
            this.startPluck(bar, from, target, rest, attack, release, delay);
          }
          return;
        }
        default: {
          let legs = 1, legDuration = duration;
          if (state.glide === "oscillate") {
            const n = state.irregular ? (jump > 0.25 ? 1 : 2) : Math.max(1, state.oscillations);
            legs = state.oscillateLegs === "2n" && !state.irregular ? 2 * n : 2 * n - 1;
            legDuration = duration / (2 * n);
            if (phone && legDuration < PHONE_MIN_LEG) {
              // Merge legs the phone could not draw: fewer, longer legs, an odd count to end on target.
              legs = Math.max(1, Math.floor(duration / PHONE_MIN_LEG));
              if (legs % 2 === 0) legs -= 1;
              legDuration = duration / legs;
            }
          }
          const ease = state.glide === "linear" ? linear : easeInOut;
          if (phone) {
            const n = legs, d = legDuration;
            this.startMove(bar, from, target, target, now + delay, n * d, (t) => {
              const leg = Math.min(n - 1, Math.floor(t / d));
              const u = ease((t - leg * d) / d);
              return leg % 2 === 1 ? 1 - u : u;
            });
          } else {
            this.startKeyframes(bar, from, target, legDuration, legs, delay, state.glide === "linear" ? "linear" : EASE_IN_OUT);
          }
        }
      }
    });
    if (this.bars.some((b) => b.spring || b.move) && !this.frame) {
      this.previousFrame = performance.now();
      this.frame = requestAnimationFrame(this.tick);
    }
  }

  private startKeyframes(bar: Bar, from: number, target: number, legDuration: number, legs: number, delay: number, easing: string) {
    bar.stop();
    bar.set(from);
    const keyframes = [{ height: `${from}px` }, { height: `${target}px` }];
    const animation = bar.el.animate(keyframes, { duration: legDuration * 1000, delay: delay * 1000, easing, iterations: legs, direction: "alternate", fill: "both" });
    bar.animation = animation;
    animation.onfinish = () => {
      // The model value wins once the animation completes (an even leg count snaps here).
      if (bar.animation !== animation) return;
      bar.animation = null;
      animation.cancel();
      bar.set(target);
    };
  }

  private startMove(bar: Bar, from: number, to: number, end: number, startAt: number, duration: number, fraction: (t: number) => number) {
    bar.stop();
    bar.set(from);
    bar.move = { from, to, end, startAt, duration, fraction };
  }

  private startPluck(bar: Bar, from: number, target: number, rest: number, attack: number, release: number, delay: number) {
    bar.stop();
    bar.set(from);
    const total = attack + release;
    const keyframes = [
      { height: `${from}px`, offset: 0, easing: EASE_OUT },
      { height: `${target}px`, offset: attack / total, easing: EASE_IN },
      { height: `${rest}px`, offset: 1 },
    ];
    const animation = bar.el.animate(keyframes, { duration: total * 1000, delay: delay * 1000, fill: "both" });
    bar.animation = animation;
    animation.onfinish = () => {
      if (bar.animation !== animation) return;
      bar.animation = null;
      animation.cancel();
      bar.set(rest);
    };
  }

  private startSpring(bar: Bar, from: number, target: number, startAt: number, k: number, c: number) {
    // An interpolating spring keeps the velocity it has at retarget; a bar at rest starts at 0,
    // and the carried velocity is capped so retargets cannot pile it up.
    const velocity = Math.max(-200, Math.min(200, bar.spring?.v ?? 0));
    bar.stop();
    bar.set(from);
    bar.spring = { x: from, v: velocity, target, startAt, k, c };
  }

  private tick = (frameNow: number) => {
    this.frame = 0;
    const dt = Math.min(0.1, (frameNow - this.previousFrame) / 1000);
    this.previousFrame = frameNow;
    const now = frameNow / 1000;
    const phone = this.options.detail === "phone";
    let live = false;
    for (const bar of this.bars) {
      const m = bar.move;
      if (m) {
        let t = now - m.startAt;
        if (t < 0) { live = true; continue; }
        if (phone) t = Math.floor(t / PHONE_STEP) * PHONE_STEP;
        if (t >= m.duration) { bar.move = null; bar.set(m.end); continue; }
        bar.shown = m.from + (m.to - m.from) * m.fraction(t);
        bar.el.style.height = `${bar.shown}px`;
        live = true;
        continue;
      }
      const s = bar.spring;
      if (!s) continue;
      if (now < s.startAt) { live = true; continue; }
      // Semi-implicit Euler in 2 ms sub-steps keeps stiff springs stable.
      const steps = Math.max(1, Math.ceil(dt / 0.002));
      const h = dt / steps;
      for (let i = 0; i < steps; i++) {
        const a = -s.k * (s.x - s.target) - s.c * s.v;
        s.v += a * h;
        s.x += s.v * h;
      }
      if (Math.abs(s.x - s.target) < 0.01 && Math.abs(s.v) < 0.2) {
        bar.spring = null;
        bar.set(s.target);
      } else {
        live = true;
        if (phone && Math.floor(now / PHONE_STEP) === Math.floor((now - dt) / PHONE_STEP)) continue;
        bar.shown = s.x;
        bar.el.style.height = `${s.x}px`;
      }
    }
    if (live) this.frame = requestAnimationFrame(this.tick);
  };
}

/** A seeded 0...1 value per update (SplitMix-style mixing of the sequence number). */
function hash(n: number): number {
  let x = (n + 1) * 0x9E3779B1 >>> 0;
  x = Math.imul(x ^ (x >>> 15), 0x85EBCA6B) >>> 0;
  x = Math.imul(x ^ (x >>> 13), 0xC2B2AE35) >>> 0;
  return ((x ^ (x >>> 16)) >>> 0) / 2 ** 32;
}

/** The clock the motion group runs on, in seconds: `performance.now()`. */
export const motionNow = () => performance.now() / 1000;
