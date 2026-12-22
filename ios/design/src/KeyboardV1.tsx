import { useEffect, useRef, type CSSProperties } from "react";
import { BAR_COUNT, animateVoiceBars, restingScale, type Samples } from "./voiceMotion";
import { Check, Close, DeleteLeft, Mic, Note, OpenApp, Return, Stop, Undo, Warning } from "./Icons";

/** Every state the keyboard can be in (ios/Keyboard/KeyboardViewController.swift):
 *  first     no keyboard session: the next tap opens Operator once to start the microphone
 *  ready     session on: a tap dictates without leaving the app
 *  recording listening, with the live waveform
 *  writing   the server is turning the audio into text
 *  inserted  the text went in; Undo and Save as note are offered
 *  error     the last dictation failed */
export type KeyboardState = "first" | "ready" | "recording" | "writing" | "inserted" | "error";

export type KeyboardProps = {
  state: KeyboardState;
  samples: Samples;
  elapsed: number;
  noteSaved: boolean;
  lastWords: number;
  onMic: () => void;
  onCancel: () => void;
  onUndo: () => void;
  onSaveNote: () => void;
  onKey: (key: string) => void;
  onMoveCursor?: (by: number) => void;
};

export function KeyboardV1(props: KeyboardProps) {
  const { state } = props;
  return (
    <div className="kb" data-state={state} data-annotate="keyboard">
      <TopBar {...props} />
      <div className="kb-center">
        <Pill {...props} />
      </div>
      <div className="kb-keys" data-annotate="key row">
        <Key label="," onPress={() => props.onKey(",")} narrow />
        <Key label="." onPress={() => props.onKey(".")} narrow />
        <Key label="?" onPress={() => props.onKey("?")} narrow />
        <Key label="space" onPress={() => props.onKey(" ")} wide />
        <Key icon={<DeleteLeft />} onPress={() => props.onKey("delete")} label="Delete" iconOnly dim />
        <Key icon={<Return />} onPress={() => props.onKey("\n")} label="Return" iconOnly dim />
      </div>
    </div>
  );
}

function TopBar({ state, elapsed, noteSaved, lastWords, onCancel, onUndo, onSaveNote }: KeyboardProps) {
  const status = {
    first: "Tap to talk. Operator opens once to start the microphone.",
    ready: "Tap to talk",
    recording: formatTime(elapsed),
    writing: "Writing…",
    inserted: `${lastWords} ${lastWords === 1 ? "word" : "words"} added`,
    error: "Couldn't reach the Operator server",
  }[state];
  return (
    <div className="kb-top" data-annotate="top bar">
      <span className="kb-status" data-annotate="status">
        {state === "recording" && <span className="rec-dot" />}
        {state === "error" && <Warning size={14} />}
        {state === "first" && <OpenApp size={13} />}
        {status}
      </span>
      <span className="kb-actions">
        {state === "recording" && (
          <button className="chip" onClick={onCancel} data-annotate="cancel"><Close size={12} /> Cancel</button>
        )}
        {state === "inserted" && (
          <>
            <button className="chip" onClick={onUndo} data-annotate="undo"><Undo size={14} /> Undo</button>
            <button className="chip" onClick={onSaveNote} disabled={noteSaved} data-annotate="save as note">
              {noteSaved ? <><Check size={14} /> Saved</> : <><Note size={14} /> Save as note</>}
            </button>
          </>
        )}
        {state === "error" && <button className="chip" data-annotate="details">Details</button>}
      </span>
    </div>
  );
}

/** The microphone: Operator's waveform in a pill, as on the Mac (mac/src/overlay). Resting bars
 *  while idle; live bars while recording (the pill turns light, like a lit key); a sweep of dots
 *  while writing. */
function Pill({ state, samples, onMic }: KeyboardProps) {
  const phase = state === "recording" ? "recording" : state === "writing" ? "processing" : "idle";
  const label = state === "recording" ? "Stop" : state === "writing" ? "Writing" : "Dictate";
  return (
    <button className="pill" data-phase={phase} onClick={onMic} disabled={state === "writing"}
            aria-label={label} data-annotate="microphone pill">
      <span className="pill-icon">{state === "recording" ? <Stop /> : <Mic size={20} />}</span>
      <Bars phase={phase} samples={samples} />
    </button>
  );
}

function Bars({ phase, samples }: { phase: "recording" | "processing" | "idle"; samples: Samples }) {
  const bars = useRef<(HTMLSpanElement | null)[]>([]);
  useEffect(() => (phase === "idle" ? undefined : animateVoiceBars(bars.current, phase, samples)), [phase, samples]);
  return (
    <span className="bars" aria-hidden="true">
      {Array.from({ length: BAR_COUNT }, (_, i) => (
        <span key={`${phase}-${i}`} ref={(el) => { bars.current[i] = el; }}
              style={phase === "idle" ? ({ "--s": restingScale(i).toFixed(4), opacity: 1 } as CSSProperties) : undefined} />
      ))}
    </span>
  );
}

function Key({ label, icon, onPress, wide, narrow, iconOnly, dim }: {
  label: string; icon?: React.ReactNode; onPress: () => void; wide?: boolean; narrow?: boolean; iconOnly?: boolean; dim?: boolean;
}) {
  return (
    <button className={`key${wide ? " wide" : ""}${narrow ? " narrow" : ""}${dim ? " dim" : ""}`}
            onClick={onPress} aria-label={label} data-annotate={`key ${label}`}>
      {iconOnly ? icon : label}
    </button>
  );
}

const formatTime = (seconds: number) => `${Math.floor(seconds / 60)}:${String(Math.floor(seconds % 60)).padStart(2, "0")}`;
