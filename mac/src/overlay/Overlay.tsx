import { useEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { BAR_COUNT, animateVoiceBars, pushSample, type Samples } from "../voiceMotion";

type Snapshot = { phase: string; level: number; bands?: number[]; text?: string; revision: number };
const desktop = isTauri();

export default function Overlay() {
  const bars = useRef<(HTMLSpanElement | null)[]>([]);
  const [phase, setPhase] = useState(desktop ? "hidden" : "recording");
  const [text, setText] = useState("");
  const [demoLevel, setDemoLevel] = useState(0.055);
  const current = useRef<Snapshot>({ phase: "hidden", level: 0, revision: -1 });
  const samples = useRef<Samples>({ current: Array(5).fill(0), bands: [] });
  useEffect(() => {
    if (!desktop) return;
    let disposed = false;
    let unlisten: (() => void) | undefined;
    const update = (snapshot: Snapshot) => {
      if (disposed || snapshot.revision <= current.current.revision) return;
      if (snapshot.phase !== current.current.phase) { samples.current.current.fill(0); samples.current.bands = []; }
      current.current = snapshot;
      pushSample(samples.current, snapshot.level, snapshot.bands);
      setPhase(snapshot.phase);
      setText(snapshot.phase === "recording" ? snapshot.text || "" : "");
    };
    // Subscribe before fetching state so refresh cannot miss a transition.
    void listen<Snapshot>("overlay-state", ({ payload }) => update(payload)).then(async stop => {
      if (disposed) { stop(); return; }
      unlisten = stop;
      update(await invoke<Snapshot>("overlay_snapshot"));
    });
    return () => { disposed = true; unlisten?.(); };
  }, []);
  useEffect(() => {
    if (desktop || phase !== "recording") return;
    // Browser-only preview input; production values always come from the microphone.
    const timer = setInterval(() => pushSample(samples.current, demoLevel), 20);
    return () => clearInterval(timer);
  }, [demoLevel, phase]);
  useEffect(() => {
    if (phase === "hidden") return;
    return animateVoiceBars(bars.current, phase === "recording" ? "recording" : "processing", samples.current);
  }, [phase]);
  return <>
    <div className="overlay-stage" data-phase={phase}>
      {text && <p className="overlay-caption" aria-live="polite">{text}</p>}
      <div className="overlay-pill" role="status" aria-label={phase === "recording" ? "Recording" : "Transcribing"}>
        <div className="overlay-bars" aria-hidden="true">{Array.from({ length: BAR_COUNT }, (_, i) => <span key={i} ref={el => { bars.current[i] = el; }} />)}</div>
      </div>
    </div>
    {!desktop && <div className="preview-controls"><strong>Overlay preview</strong><select aria-label="Preview phase" value={phase} onChange={e => setPhase(e.target.value)}><option value="recording">Recording</option><option value="transcribing">Transcribing</option><option value="hidden">Hidden</option></select><label>Voice level <input type="range" min="0" max="0.15" step="0.001" value={demoLevel} onChange={e => setDemoLevel(Number(e.target.value))}/></label><small>Preview only · live dictation uses your microphone.</small></div>}
  </>;
}
