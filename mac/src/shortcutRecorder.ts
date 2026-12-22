import { useEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { parseShortcut, withMode, type Shortcut } from "./shortcut";

/** Operator: Settings → General → Dictation shortcut is recorded. Rust's event tap captures the
 *  next modifier tap or key combination (`record_shortcut`, keyboard.rs) and sends it as
 *  `shortcut-recorded`; dictation does not start meanwhile. A shortcut held to talk stays held
 *  to talk when another key is recorded. */
export function useShortcutRecorder(current: Shortcut, choose: (shortcut: Shortcut) => void) {
  const [recording, setRecording] = useState(false);
  const [error, setError] = useState("");
  const stop = useRef<(() => void) | undefined>(undefined);
  const latest = useRef({ current, choose });
  latest.current = { current, choose };
  useEffect(() => () => { if (stop.current) { stop.current(); void invoke("record_shortcut", { active: false }).catch(() => {}); } }, []);
  function finish() {
    stop.current?.();
    stop.current = undefined;
    setRecording(false);
  }
  /** Keeps a shortcut only when the event tap or macOS accepts it (keyboard.rs refuses ⌘V, Shift
   *  alone on a letter, keys every app uses, and combinations another app registered). */
  async function use(shortcut: Shortcut) {
    try { await invoke("set_shortcut", { shortcut }); }
    catch (e) { setError(`${e}.`); return; }
    setError("");
    latest.current.choose(shortcut);
  }
  async function start() {
    if (!isTauri() || stop.current) return;
    setError("");
    setRecording(true);
    // The keys go to this window too: keep them from scrolling, closing menus or cancelling.
    const block = (event: KeyboardEvent) => { event.preventDefault(); event.stopPropagation(); };
    window.addEventListener("keydown", block, true);
    let unlisten = () => {};
    stop.current = () => { unlisten(); window.removeEventListener("keydown", block, true); };
    try {
      unlisten = await listen<{ shortcut?: string; error?: string; cancelled?: boolean }>("shortcut-recorded", ({ payload }) => {
        finish();
        if (payload.error) setError(`${payload.error}.`);
        else if (payload.shortcut && parseShortcut(payload.shortcut)) {
          const held = withMode(payload.shortcut, "hold");
          void use(parseShortcut(latest.current.current)?.mode === "hold" ? held : payload.shortcut);
        }
      });
      if (!stop.current) { unlisten(); return; }
      await invoke("record_shortcut", { active: true });
    } catch (e) {
      finish();
      setError(String(e));
    }
  }
  function cancel() {
    if (!stop.current) return;
    finish();
    void invoke("record_shortcut", { active: false }).catch(() => {});
  }
  return { recording, error, start, cancel, use };
}
