import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { EMOJI_PLACES, Keyboard, type EmojiAt, type KeyboardState } from "./Keyboard";
import { HandleSpec } from "./HandleSpec";
import { KeyboardV1 } from "./KeyboardV1";
import { Phone } from "./Phone";
import { detectLanguage, languageOfWord, type Language } from "./suggest";
import { pushSample, type Samples } from "./voiceMotion";
import { Island } from "./Island";
import "./island/island.css";

const STATES: KeyboardState[] = ["first", "ready", "recording", "writing", "inserted", "error"];
/** Pretend dictations, alternating languages: the keyboard switches to each one's language. */
const PHRASES: { text: string; language: Language }[] = [
  { text: "Sure, I'll grab a bottle of wine and some sparkling water.", language: "en" },
  { text: "Ja hoor, ik neem een fles wijn en wat bruiswater mee.", language: "nl" },
  { text: "See you around seven.", language: "en" },
  { text: "Tot straks, ik ben er rond zeven uur.", language: "nl" },
];

const params = new URLSearchParams(location.search);
const setParam = (key: string, value: string | null) => {
  const next = new URLSearchParams(location.search);
  if (value === null) next.delete(key); else next.set(key, value);
  history.replaceState(null, "", `?${next}`);
};

export function App() {
  const [theme, setTheme] = useState(params.get("theme") === "light" ? "light" : "dark");
  const [view, setView] = useState(params.has("island") ? "island" : ["all", "handle", "emoji", "island"].includes(params.get("view") ?? "") ? params.get("view")! : "one");
  const [round, setRound] = useState(params.get("v") === "1" ? "1" : "2");
  useEffect(() => { document.documentElement.dataset.theme = theme; }, [theme]);

  return (
    <div className="stage">
      <header className="controls">
        <strong>Operator keyboard</strong>
        <span className="hint">{view === "island" ? "The Live Activity waveform, fed by your microphone: tune the knobs, then copy the settings as Swift" : view === "all" ? "Every state" : view === "emoji" ? "Where the emoji key could go; tap it to open the emoji view" : view === "handle" ? "Handle position, in points from iOS's sheet edge" : "Slide down on return to dictate. While recording, the mic pauses, the waveform types a space, and the dot stays a dot"}</span>
        <span className="spacer" />
        <Segmented options={["one", "all", "emoji", "handle", "island"]} value={view} labels={{ one: "Try it", all: "All states", emoji: "Emoji key", handle: "Handle", island: "Island" }}
                   onChange={(v) => { setView(v); setParam("island", null); setParam("view", v === "one" ? null : v); }} />
        <Segmented options={["1", "2"]} value={round} labels={{ "1": "Round 1", "2": "Round 2" }}
                   onChange={(v) => { setRound(v); setParam("v", v === "1" ? "1" : null); }} />
        <Segmented options={["dark", "light"]} value={theme} labels={{ dark: "Dark", light: "Light" }}
                   onChange={(v) => { setTheme(v); setParam("theme", v === "light" ? "light" : null); }} />
      </header>
      {view === "island" ? <Island /> : view === "handle" ? <HandleSpec /> : view === "emoji" ? <EmojiPlaces /> : view === "all" ? <AllStates key={round} round={round} /> : <Interactive key={round} round={round} />}
    </div>
  );
}

/** One phone that behaves like the real keyboard (with a pretend microphone and server). */
function Interactive({ round }: { round: string }) {
  const Board = round === "1" ? KeyboardV1 : Keyboard;
  const initial = (params.get("state") as KeyboardState) ?? "first";
  const [state, setState] = useState<KeyboardState>(STATES.includes(initial) ? initial : "first");
  const [draft, setDraft] = useState(initial === "inserted" ? PHRASES[0].text : "");
  const [cursor, setCursor] = useState(initial === "inserted" ? PHRASES[0].text.length : 0);
  const [language, setLanguage] = useState<Language>(params.get("lang") === "en" ? "en" : "nl");
  // Typing: switch when the last words are surely another language.
  useEffect(() => {
    const detected = detectLanguage(draft.slice(0, cursor));
    if (detected) setLanguage(detected);
  }, [draft, cursor]);
  const insert = (text: string) => {
    setDraft((d) => d.slice(0, cursor) + text + d.slice(cursor));
    setCursor((c) => c + text.length);
  };
  const [history, setHistory] = useState<string[]>([]);
  const [noteSaved, setNoteSaved] = useState(false);
  const [lastWords, setLastWords] = useState(initial === "inserted" ? 12 : 0);
  const [phrase, setPhrase] = useState(0);
  const { samples, elapsed } = usePretendMicrophone(state === "recording");
  // The server streams the words heard so far, about 2.5 words a second, a little behind.
  const spoken = PHRASES[phrase % PHRASES.length].text.split(" ");
  const live = state === "writing" ? spoken.join(" ") : spoken.slice(0, Math.max(0, Math.floor((elapsed - 0.6) * 2.5))).join(" ");
  // Undo and Save as note stay for 6 s after a dictation, then the suggestions return.
  useEffect(() => {
    if (state !== "inserted") return;
    const timer = setTimeout(() => setState("ready"), 6000);
    return () => clearTimeout(timer);
  }, [state, noteSaved]);

  const finish = () => {
    setState("writing");
    setTimeout(() => {
      const { text, language: spoken } = PHRASES[phrase % PHRASES.length];
      setLanguage(spoken);  // the server reports each dictation's language
      setPhrase((p) => p + 1);
      setHistory((h) => [...h, draft]);
      const before = draft.slice(0, cursor);
      insert(before && !before.endsWith(" ") ? ` ${text}` : text);
      setLastWords(text.split(/\s+/).length);
      setNoteSaved(false);
      setState("inserted");
    }, 900);
  };

  const onMic = () => {
    if (state === "recording") finish();
    else if (state !== "writing") setState("recording");
  };

  const onKey = (key: string) => {
    if (key === "delete") {
      // One character, even when it is an emoji of several code units.
      const before = [...new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(draft.slice(0, cursor))].pop()?.segment ?? "";
      if (before) { setDraft((d) => d.slice(0, cursor - before.length) + d.slice(cursor)); setCursor((c) => c - before.length); }
    } else if (key === " " && cursor > 1 && draft[cursor - 1] === " " && /[\p{L}\p{N}]/u.test(draft[cursor - 2])) {
      // Double space: ". " as on iOS.
      setDraft((d) => d.slice(0, cursor - 1) + ". " + d.slice(cursor)); setCursor((c) => c + 1);
    } else insert(key);
    if (state === "inserted" || state === "error") setState("ready");
  };

  return (
    <Fit>
      <Phone draft={draft} cursor={cursor} micOn={state !== "first"}>
        <Board state={state} samples={samples} elapsed={elapsed} noteSaved={noteSaved} lastWords={lastWords}
                  onMic={onMic} onCancel={() => setState("ready")} onKey={onKey}
                  context={draft.slice(0, cursor)}
                  live={live}
                  language={language}
                  onSuggestion={(word) => {
                    const chosen = languageOfWord(word);
                    if (chosen) setLanguage(chosen);
                    const partial = draft.slice(0, cursor).match(/[\p{L}']*$/u)?.[0] ?? "";
                    const start = cursor - partial.length;
                    setDraft((d) => d.slice(0, start) + word + " " + d.slice(cursor));
                    setCursor(start + word.length + 1);
                  }}
                  onMoveCursor={(by) => setCursor((c) => Math.max(0, Math.min(draft.length, c + by)))}
                  onUndo={() => { setDraft(history.at(-1) ?? ""); setCursor((history.at(-1) ?? "").length); setHistory((h) => h.slice(0, -1)); setState("ready"); }}
                  onSaveNote={() => setNoteSaved(true)} />
      </Phone>
    </Fit>
  );
}

function AllStates({ round }: { round: string }) {
  const Board = round === "1" ? KeyboardV1 : Keyboard;
  const { samples } = usePretendMicrophone(true);
  return (
    <div className="grid">
      {STATES.filter((state) => state !== "writing").map((state) => (
        <figure key={state}>
          <div className="mini">
            <Phone draft={state === "inserted" ? PHRASES[0].text : state === "first" || state === "ready" ? "" : "Sure, "} micOn={state !== "first"}>
              <Board state={state} samples={samples} elapsed={4} noteSaved={false} lastWords={12} live="I'll grab a bottle of wine and some sparkling"
                        onMic={() => {}} onCancel={() => {}} onUndo={() => {}} onSaveNote={() => {}} onKey={() => {}} />
            </Phone>
          </div>
          <figcaption>{state}</figcaption>
        </figure>
      ))}
    </div>
  );
}

/** The emoji key's candidate places side by side. */
function EmojiPlaces() {
  const { samples } = usePretendMicrophone(false);
  return (
    <div className="grid">
      {(Object.keys(EMOJI_PLACES) as EmojiAt[]).map((place) => (
        <figure key={place}>
          <div className="mini">
            <Phone draft="" micOn>
              <Keyboard state="ready" emojiAt={place} samples={samples} elapsed={0} noteSaved={false} lastWords={0}
                        onMic={() => {}} onCancel={() => {}} onUndo={() => {}} onSaveNote={() => {}} onKey={() => {}} />
            </Phone>
          </div>
          <figcaption>{EMOJI_PLACES[place]} · <a href={`?state=ready&emoji=${place}`}>try it</a></figcaption>
        </figure>
      ))}
    </div>
  );
}

/** Scales the phone to the window's height, so it fits T3's browser pane. */
function Fit({ children }: { children: React.ReactNode }) {
  const box = useRef<HTMLDivElement>(null);
  const [scale, setScale] = useState(1);
  useLayoutEffect(() => {
    const update = () => {
      const el = box.current;
      if (!el) return;
      setScale(Math.min(1, (el.clientHeight - 24) / 980, (el.clientWidth - 24) / 464));
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(box.current!);
    return () => observer.disconnect();
  }, []);
  return (
    <div className="fit" ref={box}>
      <div style={{ transform: `scale(${scale})`, transformOrigin: "top center" }}>{children}</div>
    </div>
  );
}

/** Speech-like levels every 40 ms (syllables inside words, pauses between them), as the
 *  native meter would send. */
function usePretendMicrophone(on: boolean): { samples: Samples; elapsed: number } {
  const samples = useRef<number[]>(Array(5).fill(0));
  const [elapsed, setElapsed] = useState(0);
  useEffect(() => {
    if (!on) return;
    samples.current.fill(0);
    const started = performance.now();
    let t = 0;
    const timer = setInterval(() => {
      t += 0.04;
      const word = Math.sin(t * 2.1) > -0.35 ? 1 : 0.05;
      const syllable = 0.5 + 0.5 * Math.sin(t * 17 + Math.sin(t * 3) * 2);
      pushSample(samples, Math.max(0, word * syllable * (0.05 + Math.random() * 0.07)));
      setElapsed((performance.now() - started) / 1000);
    }, 40);
    return () => clearInterval(timer);
  }, [on]);
  return { samples, elapsed };
}

function Segmented<T extends string>({ options, value, labels, onChange }: {
  options: T[]; value: T; labels: Record<T, string>; onChange: (value: T) => void;
}) {
  return (
    <span className="segmented">
      {options.map((option) => (
        <button key={option} data-active={option === value} onClick={() => onChange(option)}>{labels[option]}</button>
      ))}
    </span>
  );
}
