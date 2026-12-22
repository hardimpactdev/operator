import { useEffect, useRef, type CSSProperties } from "react";
import { isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { BAR_COUNT, animateVoiceBars, pushSample, restingScale, type Samples, type VoicePhase } from "./voiceMotion";

type Snapshot = { phase: string; level: number; bands?: number[]; revision: number };

/** The overlay's waveform, scaled for the status card: same bars and the same band levels.
 *  While recording it reads the meter from the overlay's own state events into a ref, so the
 *  20 ms frames never re-render React; only a phase change does. */
export function VoiceBars({ phase }: { phase: VoicePhase }) {
  const bars = useRef<(HTMLSpanElement | null)[]>([]);
  const samples = useRef<Samples>({ current: Array(5).fill(0), bands: [] });
  useEffect(() => { samples.current.current.fill(0); samples.current.bands = []; }, [phase]);
  useEffect(() => {
    if (phase !== "recording" || !isTauri()) return;
    let disposed = false, revision = -1, stop: (() => void) | undefined;
    void listen<Snapshot>("overlay-state", ({ payload }) => {
      if (payload.revision <= revision) return;
      revision = payload.revision;
      if (payload.phase === "recording") pushSample(samples.current, payload.level, payload.bands);
    }).then(unlisten => { if (disposed) unlisten(); else stop = unlisten; });
    return () => { disposed = true; stop?.(); };
  }, [phase]);
  useEffect(() => phase === "idle" ? undefined : animateVoiceBars(bars.current, phase, samples.current), [phase]);
  return <div className="voice-bars" data-phase={phase} aria-hidden="true">
    {Array.from({ length: BAR_COUNT }, (_, i) => <span key={i} ref={el => { bars.current[i] = el; }} style={phase === "idle" ? { "--s": restingScale(i).toFixed(4), opacity: 1 } as CSSProperties : undefined}/>)}
  </div>;
}
