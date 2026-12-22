// The simulator's live objects, made once per page: the microphone, the publisher, the
// reference engine and the bars' fan-out. Island.tsx reads them, so a Fast Refresh of the
// component (every save) keeps the microphone and the publisher running and only re-attaches.
import { AudioInput, type Window } from "./audio";
import { finalSettings, Publisher, type ContentState, type PublishEvent } from "./engine";
import type { MotionGroup, MotionOptions } from "./motion";
import { ReferenceMotion } from "./reference";

/** Published states fan out to every bar row through this. */
export class Bus {
  latest: ContentState | null = null;
  motion: MotionOptions = { detail: "full" };
  /** The 1× lock-screen row's group, read for the similarity readout. */
  lockGroup: MotionGroup | null = null;
  private listeners = new Set<(state: ContentState) => void>();
  subscribe(fn: (state: ContentState) => void) { this.listeners.add(fn); return () => { this.listeners.delete(fn); }; }
  emit(state: ContentState) { this.latest = state; for (const fn of this.listeners) fn(state); }
}

export const session = {
  audio: new AudioInput(),
  publisher: new Publisher(finalSettings()),
  bus: new Bus(),
  reference: new ReferenceMotion(),
  /** The reference engine's input level, 0...1. */
  referenceLevel: { current: 0 },
  strip: { windows: [] as Window[], publishes: [] as PublishEvent[] },
  centres: { reference: [] as number[], island: [] as number[] },
  state: { running: false, paused: false, elapsed: 0, lastTick: 0 },
  /** Simulator aid: a slow gain (dB) applied to the windows before the publisher, and the raw
   *  window peaks of the last 10 s it is derived from. */
  autoGain: { on: false, db: 0, peaks: [] as { end: number; rms: number }[] },
  /** Set when the page unmounts; a Fast Refresh re-runs the effects and clears it. */
  unmountTimer: 0,
};
(window as unknown as { island: unknown }).island = session;
