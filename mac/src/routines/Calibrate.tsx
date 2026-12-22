import { useEffect, useRef, useState } from "react";
import { calibrationRecorder, hints, printFolder, takes } from "./calibration";
import type { TriggerAction } from "./triggers";

/** Calibration for one room or app: ten takes after a beep. The speech worker stores each take as a
 *  print (Model/CommandPrints.swift), so commands that sound like them reach the target; another
 *  round adds ten more. No word review: heard words such as "Gone" misfired as
 *  trigger phrases. Main window only. */
export function Calibrate({ action, name, done }: { action: TriggerAction; name: string; done: (message: string) => void }) {
  const [heard, setHeard] = useState<string[]>([]);
  const [recording, setRecording] = useState(false);
  const [error, setError] = useState("");
  const stopped = useRef(false);
  const prompts = hints(action.kind, name);
  useEffect(() => () => { stopped.current = true; calibrationRecorder()?.stop(); }, []);

  async function run() {
    const recorder = calibrationRecorder();
    if (!recorder) { setError("Calibration needs the main Operator window."); return; }
    stopped.current = false; setError(""); setRecording(true);
    const got = [...heard];
    try {
      while (got.length < takes && !stopped.current) {
        got.push((await recorder.record(printFolder(action))).trim());
        setHeard([...got]);
      }
    } catch (e) { setError(e instanceof Error ? e.message : String(e)); }
    finally { setRecording(false); }
    if (got.length >= takes) {
      done(`Calibrated “${name}” with ${got.length} takes. Calibrate again to add ${takes} more.`);
    }
  }

  return <div className="calibrate">
    <p className="meta">Say the command after each beep, {takes} times. Each take stops by itself after 3 seconds. Vary it a little, as you would with Touch ID. Takes you already recorded stay when you stop early.</p>
    <p className="calibrate-prompt" aria-live="polite">{heard.length < takes ? `${heard.length + 1}/${takes}: ${prompts[heard.length]}` : "Done"}</p>
    {heard.length > 0 && <p className="meta">Heard: {heard.map(h => h || "(nothing)").join(" · ")}</p>}
    {error && <p className="notice" role="status">{error}</p>}
    <div className="button-row">
      {!recording && <button className="primary" onClick={() => void run()}>{heard.length ? "Continue" : "Start"}</button>}
      {recording && <button onClick={() => { stopped.current = true; calibrationRecorder()?.stop(); }}>Pause</button>}
      <button onClick={() => done(heard.length ? `Kept ${heard.length} takes for “${name}”.` : "")} disabled={recording}>{heard.length ? "Finish" : "Cancel"}</button>
    </div>
  </div>;
}
