import { useEffect, useRef, useState } from "react";
import type { Samples } from "./voiceMotion";
import { animateWideBars, barsFor } from "./wideBars";
import { Check, Close, DeleteLeft, EnterBars, Pause, PauseLine, Play, PlayLine, WifiOff, Mic, Note, Return, Stop, Undo } from "./Icons";
import { SPACE_LABELS, suggest, type Language } from "./suggest";
import { EmojiPanel, EmojiResults, EmojiSearchField, RECENT_START, Smiley, bump } from "./Emoji";

/** Every state the keyboard can be in (ios/Keyboard/KeyboardViewController.swift):
 *  first     no keyboard session: the next dictation opens Operator once to start the microphone
 *  ready     session on: dictation works without leaving the app
 *  recording listening; the space bar turns into the live waveform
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
  /** Text before the cursor, for suggestions. */
  context?: string;
  /** The typing language (detected from typing and dictation); suggestions follow it. */
  language?: Language;
  onSuggestion?: (word: string) => void;
  /** The words heard so far while recording (streamed from the server), shown in the strip. */
  live?: string;
  /** Where the emoji key sits. The default is the front of the a–s–d row. */
  emojiAt?: EmojiAt;
};

export type EmojiAt = "mic" | "row" | "bottom" | "period" | "strip";
export const EMOJI_PLACES: Record<EmojiAt, string> = {
  mic: "Where the record key was",
  row: "Front of the a–s–d row",
  bottom: "Bottom row, left of the record key",
  period: "In place of . (double space types .)",
  strip: "Left end of the suggestion bar",
};

const ROWS = ["qwertyuiop", "asdfghjkl", "zxcvbnm"];
const NUMBERS = ["1234567890", "-/:;()$&@\"", ".,?!'"];

/** Round 2 (from a reference image): a full keyboard in soft dark keys,
 *  suggestions on top, a red delete key, a dictation key right of space (and the Operator button at
 *  the top right); while recording the space bar becomes the waveform. Holding space is the iOS
 *  trackpad for the cursor. */
const clock = (seconds: number) => `${Math.floor(seconds / 60)}:${String(Math.floor(seconds % 60)).padStart(2, "0")}`;

export function Keyboard(props: KeyboardProps) {
  const { state, onKey } = props;
  const [shift, setShift] = useState(false);
  const [numbers, setNumbers] = useState(false);
  const [trackpad, setTrackpad] = useState(false);
  // Emoji: the key sits at the front of the a–s–d row; the slot left of space
  // stays empty until a recording needs it for the mic and timer. Dictation is a swipe down on
  // return. Other `emoji=` values are the earlier tries.
  const emojiParam = new URLSearchParams(location.search).get("emoji") as EmojiAt | null;
  const emojiAt: EmojiAt = props.emojiAt ?? (emojiParam && emojiParam in EMOJI_PLACES ? emojiParam : "row");
  // The emoji view ("view"), and its search ("search"): the letters type into the search field.
  const panelParam = new URLSearchParams(location.search).get("panel");
  const [emoji, setEmojiMode] = useState<"off" | "view" | "search">(panelParam === "emoji" ? "view" : panelParam === "emoji-search" ? "search" : "off");
  const setEmoji = (on: boolean) => { setEmojiMode(on ? "view" : "off"); setQuery(""); setListening(false); };
  const [query, setQuery] = useState(new URLSearchParams(location.search).get("q") ?? "");
  const [recent, setRecent] = useState(RECENT_START);
  const [listening, setListening] = useState(false);
  const listenTimer = useRef<number | null>(null);
  const searching = emoji === "search";
  // Minimal mode: the handle at the top switches between the full keyboard and
  // a calm one with a wide dictation bar and one row of keys. The handle also fills the strip iOS
  // leaves above a keyboard after a globe switch (about 17 pt), as Dictus's bar does.
  const [minimal, setMinimal] = useState(new URLSearchParams(location.search).get("mode") === "minimal");
  const live = state === "recording" || state === "writing";
  // Offline: the server dot is red and space stays space; a tap on the
  // dictation key shows a short notice over the strip instead of recording (with an error haptic).
  const [notice, setNotice] = useState(false);
  // Pause: holds the recording without ending it; Resume continues.
  const [paused, setPaused] = useState(false);
  useEffect(() => { if (state !== "recording") setPaused(false); }, [state]);
  // Slide-down on return: the bottom row previews the record bar. 0 is the idle row,
  // 1 is the record bar. Releasing past the threshold starts dictation; sliding back cancels.
  const [dictate, setDictate] = useState(live ? 1 : 0);
  const [dictatePhase, setDictatePhase] = useState<"idle" | "scrub" | "settle">("idle");
  const settleTimer = useRef<number | null>(null);
  const wasLive = useRef(live);
  // Leaving the recording eases the keys back to the idle row. Starting it holds them
  // at the recording widths, which the swipe already reached.
  useEffect(() => {
    const was = wasLive.current;
    wasLive.current = live;
    if (live) {
      if (settleTimer.current !== null) { clearTimeout(settleTimer.current); settleTimer.current = null; }
      setDictate(1);
      setDictatePhase("idle");
      return;
    }
    if (!was) return;
    setDictatePhase("settle");
    settleTimer.current = window.setTimeout(() => { settleTimer.current = null; setDictate(0); }, 20);
  }, [live]);
  useEffect(() => {
    if (dictatePhase !== "settle" || dictate !== 0) return;
    const timer = window.setTimeout(() => setDictatePhase("idle"), 240);
    return () => clearTimeout(timer);
  }, [dictatePhase, dictate]);
  const scrubDictate = (progress: number, settle = false) => {
    if (settleTimer.current !== null) { clearTimeout(settleTimer.current); settleTimer.current = null; }
    if (settle) {
      // Turn the 100 ms ease on while the row is still at the finger, then let it return.
      // A timeout, not a frame: a hidden preview tab does not run animation frames.
      setDictatePhase("settle");
      settleTimer.current = window.setTimeout(() => { settleTimer.current = null; setDictate(0); }, 20);
      return;
    }
    setDictate(progress);
    setDictatePhase(progress > 0 ? "scrub" : "idle");
  };
  const noticeTimer = useRef<number | null>(null);
  const mic = () => {
    if (state !== "error") { props.onMic(); return; }
    scrubDictate(0, true);
    setNotice(true);
    if (noticeTimer.current !== null) clearTimeout(noticeTimer.current);
    noticeTimer.current = window.setTimeout(() => setNotice(false), 3000);
  };
  const boardProps = { ...props, onMic: mic };
  const minStrip = new URLSearchParams(location.search).get("min") === "strip";
  const offline = notice && (
    <div className="offline-notice" role="status" data-annotate="offline notice (after a tap on the dictation key)">
      <WifiOff size={15} />No connection to the Operator server
    </div>
  );
  // While searching emoji, keys type into the search field instead of the app.
  const keyTarget = (key: string) => {
    if (!searching) { onKey(key); return; }
    if (key === "delete") setQuery((q) => q.slice(0, -1));
    else if (key !== "\n") setQuery((q) => q + key);
  };
  const type = (key: string) => {
    keyTarget(shift && !numbers ? key.toUpperCase() : key);
    setShift(false);
  };
  const pickEmoji = (e: string) => { onKey(e); setRecent((r) => bump(r, e)); };
  // Voice search (mockup): Operator's dictation fills the query; here a fixed word after 1.6 s.
  const voiceSearch = () => {
    if (listenTimer.current !== null) clearTimeout(listenTimer.current);
    if (listening) { setListening(false); return; }
    setEmojiMode("search"); setListening(true);
    listenTimer.current = window.setTimeout(() => { setListening(false); setQuery(props.language === "en" ? "party" : "feest"); }, 1600);
  };
  const rows = numbers ? NUMBERS : ROWS;

  // Minimal mode uses the full keyboard's bottom row: no dictate bar.
  // `place` keeps the emoji-key experiments on the full keyboard only.
  const place: EmojiAt = minimal ? "mic" : emojiAt;
  // The real bottom row morphs its own keys into the recording keys. One bar is not drawn behind them.
  const morph = (place === "mic" || place === "row") && !searching;
  const timeLabel = state === "writing" ? "…" : clock(props.elapsed);
  const bottomRow = (
    <div className="row bottom" data-annotate={minimal ? "minimal key row" : "row 4"} data-slot-empty={morph && place === "row" ? "true" : undefined}
         data-dictate-phase={dictatePhase === "idle" ? undefined : dictatePhase}
         data-recording={live ? "true" : undefined}
         style={{ "--dictate": dictate } as React.CSSProperties}>
      {morph ? (
        <div className="bottom-idle">
          <button className="k2 fn wide-1 slot-cancel" data-annotate="123"
                  aria-label={live ? "Cancel" : (numbers ? "Letters" : "Numbers")}
                  onClick={() => live ? props.onCancel() : setNumbers((n) => !n)} disabled={state === "writing"}>
            <span className="key-ink idle">{numbers ? "ABC" : "123"}</span>
            <span className="key-ink rec"><Close size={22} /></span>
          </button>
          <button className="k2 fn slot-time" data-annotate="duration" disabled={state === "writing"}
                  aria-label={live ? (paused ? "Resume microphone" : "Pause microphone") : "Emoji"}
                  tabIndex={!live && place === "row" ? -1 : undefined}
                  onClick={() => { if (live) setPaused((p) => !p); else if (place !== "row") setEmoji(true); }}>
            <span className="key-ink idle">{place !== "row" && <Smiley />}</span>
            <span className="key-ink rec rec-mic">
              <span className="mic-mark" data-muted={paused || undefined}><Mic size={16} /></span>
              <span className="rec-clock">{timeLabel}</span>
            </span>
          </button>
          <SpaceBar {...boardProps} morph paused={paused} setTrackpad={setTrackpad} />
          <button className="k2 fn slot-pause" data-annotate="period" aria-label="Period" onClick={() => onKey(".")}>
            <span className="key-ink">.</span>
          </button>
          <ReturnKey onReturn={live ? mic : () => onKey("\n")} onDictate={live ? undefined : mic}
                     onScrub={scrubDictate} offline={state === "error"} recording={live} disabled={state === "writing"} />
        </div>
      ) : live && !searching ? (
        <DictationBar {...boardProps} controls paused={paused} onPause={() => setPaused((p) => !p)}
                      onSubmit={mic} />
      ) : <div className="bottom-idle">
      <button className="k2 fn wide-1" onClick={() => setNumbers((n) => !n)} data-annotate="123"><span className="key-ink">{numbers ? "ABC" : "123"}</span></button>
      {searching ? <>
        <MicKey {...boardProps} state={listening ? "recording" : "ready"} onMic={voiceSearch} />
        <SpaceBar {...boardProps} onKey={keyTarget} setTrackpad={setTrackpad} />
        <button className="k2 done" onClick={() => setEmoji(false)} aria-label="Done" data-annotate="done (back to the keyboard)"><span className="key-ink"><Check size={22} /></span></button>
      </> : <>
      {place === "bottom" && <EmojiKey onPress={() => setEmoji(true)} />}
      {place === "mic"
        ? <EmojiKey onPress={() => setEmoji(true)} />
        : <MicKey {...boardProps} />}
      <SpaceBar {...boardProps} state={place === "mic" && live ? "ready" : props.state} setTrackpad={setTrackpad} />
      {place === "period" ? <EmojiKey onPress={() => setEmoji(true)} />
        : <button className="k2 fn" onClick={() => onKey(".")} data-annotate="period"><span className="key-ink">.</span></button>}
      {place === "mic"
        ? <ReturnKey onReturn={() => onKey("\n")} onDictate={live ? undefined : mic} onScrub={scrubDictate} offline={state === "error"} />
        : <button className="k2 fn return" onClick={() => onKey("\n")} aria-label="Return" data-annotate="return"><span className="key-ink"><Return size={22} /></span></button>}
      </>}
      </div>}
    </div>
  );

  if (minimal) {
    return (
      <div className="kb2" data-state={state} data-minimal="true" data-min-strip={minStrip} data-trackpad={trackpad} data-notice={notice} data-emoji={emoji} data-annotate="keyboard (minimal)">
        <Handle onToggle={() => setMinimal(false)} minimal />
        {offline}
        {emoji === "off" ? minStrip && <Strip {...props} state={live ? "ready" : props.state} paused={paused} onPause={() => setPaused((p) => !p)} />
          : <EmojiSearchField query={query} searching={searching} listening={listening} onOpen={() => setEmojiMode("search")}
                              onDismiss={() => { setEmojiMode("view"); setQuery(""); setListening(false); }} />}
        {searching && <EmojiResults query={query} recent={recent} onPick={pickEmoji} />}
        {emoji === "view" ? <EmojiPanel recent={recent} onEmoji={pickEmoji} onDelete={() => onKey("delete")} onClose={() => setEmoji(false)} /> : (
          <div className="kb2-rows">
            {(numbers || searching) && <>
              <div className="row" data-annotate="row 1">
                {[...rows[0]].map((key, i) => (
                  <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} hint={numbers ? undefined : String((i + 1) % 10)} onPress={() => type(key)} />
                ))}
              </div>
              <div className="row inset" data-annotate="row 2">
                {[...rows[1]].map((key) => <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} onPress={() => type(key)} />)}
              </div>
              <div className="row" data-annotate="row 3">
                <button className="k2 fn wide-1" data-active={shift} onClick={() => setShift((s) => !s)} aria-label="Shift" data-annotate="shift">
                  <ShiftIcon filled={shift} />
                </button>
                {[...rows[2]].map((key) => <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} onPress={() => type(key)} />)}
                <button className="k2 delete wide-1" onClick={() => keyTarget("delete")} aria-label="Delete" data-annotate="delete"><DeleteLeft size={22} /></button>
              </div>
            </>}
            {bottomRow}
          </div>
        )}
      </div>
    );
  }

  return (
    <div className="kb2" data-state={state} data-trackpad={trackpad} data-notice={notice} data-emoji={emoji} data-annotate="keyboard">
      <Handle onToggle={() => setMinimal(true)} />
      {offline}
      {emoji === "off" ? <Strip {...props} state={morph && live ? "ready" : props.state} paused={paused} onPause={() => setPaused((p) => !p)} onEmoji={emojiAt === "strip" ? () => setEmoji(true) : undefined} />
        : <EmojiSearchField query={query} searching={searching} listening={listening} onOpen={() => setEmojiMode("search")}
                            onDismiss={() => { setEmojiMode("view"); setQuery(""); setListening(false); }} />}
      {searching && <EmojiResults query={query} recent={recent} onPick={pickEmoji} />}
      {emoji === "view" ? <EmojiPanel recent={recent} onEmoji={pickEmoji} onDelete={() => onKey("delete")} onClose={() => setEmoji(false)} /> :
      <div className={`kb2-rows${live ? " live" : ""}`}>
        <div className="row" data-annotate="row 1">
          {[...rows[0]].map((key, i) => (
            <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} hint={numbers ? undefined : String((i + 1) % 10)} onPress={() => type(key)} />
          ))}
        </div>
        <div className={`row${!numbers && emojiAt === "row" ? "" : " inset"}`} data-annotate="row 2">
          {!numbers && emojiAt === "row" && (
            // While searching, the same key goes back to the normal keyboard.
            <EmojiKey label={searching ? "Back to keyboard" : "Emoji"} onPress={() => setEmoji(!searching)} />
          )}
          {[...rows[1]].map((key) => <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} onPress={() => type(key)} />)}
        </div>
        <div className="row" data-annotate="row 3">
          <button className="k2 fn wide-1" data-active={shift} onClick={() => setShift((s) => !s)} aria-label="Shift" data-annotate="shift">
            <ShiftIcon filled={shift} />
          </button>
          {[...rows[2]].map((key) => <LetterKey key={key} label={shift && !numbers ? key.toUpperCase() : key} onPress={() => type(key)} />)}
          <button className="k2 delete wide-1" onClick={() => keyTarget("delete")} aria-label="Delete" data-annotate="delete"><DeleteLeft size={22} /></button>
        </div>
        {bottomRow}
      </div>}
    </div>
  );
}

/** The strip above the keys: suggestions while typing ("as typed", best, other; tap to replace
 *  the word), the timer and Cancel while recording, Undo and Save as note after a dictation. */
function Strip({ state, paused = false, onPause, elapsed, noteSaved, context = "", language = "nl", onCancel, onUndo, onSaveNote, onSuggestion, onEmoji }: KeyboardProps & { paused?: boolean; onPause?: () => void; onEmoji?: () => void }) {
  // While recording: Cancel, the timer and Pause / Resume above the keys.
  if (state === "recording" || state === "writing") {
    const writing = state === "writing";
    return (
      <div className="strip rec-strip controls" data-annotate="strip (recording: cancel, timer, pause)">
        <button className="strip-action" onClick={onCancel} disabled={writing}><Close size={12} />Cancel</button>
        <span className="strip-status" data-paused={paused}><span className="rec-dot" />{writing ? "Writing…" : paused ? "Paused" : clock(elapsed)}</span>
        <button className="strip-action" disabled={writing} onClick={onPause}>{paused ? <><Play size={12} weight="semibold" />Resume</> : <><Pause size={12} weight="semibold" />Pause</>}</button>
      </div>
    );
  }
  if (state === "inserted") {
    return (
      <div className="strip actions" data-annotate="strip (after dictation)">
        <button className="strip-action" onClick={onUndo}><Undo size={15} />Undo</button>
        <span className="divider" />
        <button className="strip-action" onClick={onSaveNote} disabled={noteSaved}>
          {noteSaved ? <><Check size={15} />Saved</> : <><Note size={15} />Save as note</>}
        </button>
      </div>
    );
  }
  const { typed, words } = suggest(context, language);
  const slots = typed !== undefined ? [`\u201c${typed}\u201d`, ...words] : words;
  return (
    <div className="strip" data-emoji={!!onEmoji} data-annotate="strip (suggestions)">
      {onEmoji && <button className="strip-emoji" onClick={onEmoji} aria-label="Emoji" data-annotate="emoji key (strip)"><Smiley size={22} /></button>}
      {[0, 1, 2].map((i) => (
        <button key={i} className={`suggestion${i === 1 ? " best" : ""}`} disabled={!slots[i]}
                onClick={() => slots[i] && onSuggestion?.(i === 0 && typed !== undefined ? typed : slots[i])}>
          {slots[i] ?? ""}
        </button>
      ))}
    </div>
  );
}


/** Space. A tap types a space. Holding it (350 ms) is the iOS trackpad: the keys go blank and
 *  dragging moves the text cursor (about one character per 8 points sideways, one line per 22
 *  points up or down). On the morphed row the waveform is this same key: a tap still types a
 *  space, so words can be spaced while the recording continues. */
function SpaceBar({ state, samples, onMic, onKey, onMoveCursor, setTrackpad, language = "nl", morph = false, paused = false }: KeyboardProps & { setTrackpad: (on: boolean) => void; morph?: boolean; paused?: boolean }) {
  const timer = useRef<number | null>(null);
  const drag = useRef<{ x: number; y: number; on: boolean } | null>(null);
  const live = state === "recording" || state === "writing";
  const down = (e: React.PointerEvent) => {
    if (!morph && state === "recording") { onMic(); return; }
    if (!morph && live) return;
    try { e.currentTarget.setPointerCapture(e.pointerId); } catch { /* the pointer is already gone */ }
    drag.current = { x: e.clientX, y: e.clientY, on: false };
    timer.current = window.setTimeout(() => {
      if (drag.current) { drag.current.on = true; setTrackpad(true); }
    }, 350);
  };
  const move = (e: React.PointerEvent) => {
    const d = drag.current;
    if (!d?.on) return;
    const columns = Math.trunc((e.clientX - d.x) / 8);
    const lines = Math.trunc((e.clientY - d.y) / 22);
    if (columns) { onMoveCursor?.(columns); d.x += columns * 8; }
    if (lines) { onMoveCursor?.(lines * 34); d.y += lines * 22; }  // about 34 characters per line in the field
  };
  const up = () => {
    if (timer.current !== null) clearTimeout(timer.current);
    timer.current = null;
    const d = drag.current;
    drag.current = null;
    if (!d) return;
    if (d.on) setTrackpad(false);
    else onKey(" ");
  };
  const meter = <Meter phase={state === "recording" && !paused ? "recording" : "processing"} samples={samples} />;
  return (
    <button className={`k2 space${live && !morph ? " live" : ""}${morph ? " slot-wave" : ""}`} onPointerDown={down} onPointerMove={move} onPointerUp={up}
            onPointerCancel={up} disabled={!morph && state === "writing"}
            aria-label={morph || state !== "recording" ? "Space, hold to move the cursor" : "Stop"}
            data-annotate="space bar / trackpad / waveform">
      {(!live || morph) && (
        <span className="key-ink idle">
          <span className="space-label" key={SPACE_LABELS[language]}>
            {SPACE_LABELS[language]}
          </span>
        </span>
      )}
      {live && !morph && meter}
      {morph && <span className="key-ink rec">{meter}</span>}
    </button>
  );
}

/** How far the finger travels for the full bottom-row preview, and how far (as a fraction of
 *  that) it must still be on release before dictation starts. Sliding back below it cancels. */
const DICTATE_TRAVEL = 48;
const DICTATE_COMMIT = 0.7;

/** Return. A tap inserts a newline. A downward swipe previews the record bar and, past the
 *  threshold, starts dictation. It does not insert the newline. Sliding back undoes the preview. */
function ReturnKey({ onReturn, onDictate, onScrub, offline, recording = false, disabled = false }: { onReturn: () => void; onDictate?: () => void; onScrub?: (progress: number, settle?: boolean) => void; offline?: boolean; recording?: boolean; disabled?: boolean }) {
  const drag = useRef<{ x: number; y: number; progress: number; moved: boolean } | null>(null);
  const down = (e: React.PointerEvent) => {
    try { e.currentTarget.setPointerCapture(e.pointerId); } catch { /* the pointer is already gone */ }
    drag.current = { x: e.clientX, y: e.clientY, progress: 0, moved: false };
  };
  const move = (e: React.PointerEvent) => {
    const d = drag.current;
    if (!d || !onDictate) return;
    const dx = e.clientX - d.x;
    const dy = e.clientY - d.y;
    // A downward swipe. Once it has started, sliding back up reduces it.
    if (!d.moved && (dy < 6 || dy <= Math.abs(dx))) return;
    const progress = Math.max(0, Math.min(1, dy / DICTATE_TRAVEL));
    d.progress = progress;
    d.moved = true;
    onScrub?.(progress);
  };
  const up = (insert: boolean) => {
    const d = drag.current;
    drag.current = null;
    if (!d) return;
    if (d.moved && onDictate && d.progress >= DICTATE_COMMIT) {
      onScrub?.(1);
      onDictate();
      return;
    }
    if (d.moved) { onScrub?.(0, true); return; }
    if (insert) onReturn();
  };
  return (
    <button className="k2 fn return slot-stop" onPointerDown={down} onPointerMove={move} onPointerUp={() => up(true)}
            onPointerCancel={() => up(false)} disabled={disabled}
            aria-label={recording ? "Stop" : onDictate ? "Return, swipe down to dictate" : "Return"}
            data-annotate={recording ? "stop (return while recording)" : onDictate ? "return (swipe down: dictate)" : "return"}>
      <span className="key-ink idle">
        <EnterBars size={22} />
        {onDictate && <span className="server-dot" data-status={offline ? "error" : "ok"}
                            title={offline ? "Operator server unreachable" : "Connected to the Operator server"} />}
      </span>
      <span className="key-ink rec"><Stop size={22} /></span>
    </button>
  );
}

/** Operator's dictation key, right of space: tap to talk, tap again to stop. The dot (top right)
 *  is the Operator server: teal when connected, red when it cannot be reached. */
/** Opens the emoji view, or, while searching, returns to the normal keyboard. As wide as a letter. */
function EmojiKey({ onPress, label = "Emoji" }: { onPress: () => void; label?: string }) {
  return <button className="k2 fn emoji-key" onClick={onPress} aria-label={label} data-annotate="emoji key"><span className="key-ink"><Smiley /></span></button>;
}

/** The handle at the top centre (like iOS's sheet grabber): tap to switch modes. */
function Handle({ onToggle, minimal }: { onToggle: () => void; minimal?: boolean }) {
  return (
    <button className="handle" onClick={onToggle} aria-label={minimal ? "Full keyboard" : "Minimal keyboard"}
            data-annotate="handle (tap: minimal / full)">
      <span />
    </button>
  );
}

/** Minimal mode's dictation bar: the whole width is the microphone; while recording it holds the
 *  Mac waveform and turns red, as the dictation key does. */
function DictationBar({ state, samples, elapsed, onMic, onCancel, controls, paused, onPause, onSubmit }: KeyboardProps & { controls?: boolean; paused?: boolean; onPause?: () => void; onSubmit?: () => void }) {
  const live = state === "recording" || state === "writing";
  if (live && controls) {
    // Recording with the controls inside the bar. The full keyboard puts Pause and Submit
    // (the return key) on the right. Minimal mode keeps the single Pause pill.
    const stop = (e: React.MouseEvent) => e.stopPropagation();
    const writing = state === "writing";
    return (
      <div className="dictation-bar with-controls" data-live="true" data-annotate="dictation bar (recording, controls inside)">
        <span className="bar-side">
          <button className="bar-icon" onClick={(e) => { stop(e); onCancel(); }} disabled={writing} aria-label="Cancel"><Close size={onSubmit ? 22 : 14} /></button>
          <span className="bar-time" data-paused={paused}>{writing ? "…" : clock(elapsed)}</span>
        </span>
        <button className="bar-wave" onClick={onMic} disabled={writing} aria-label="Stop">
          <Meter phase={state === "recording" && !paused ? "recording" : "processing"} samples={samples} />
        </button>
        {onSubmit ? (
          <span className="bar-actions">
            <button className="bar-key" onClick={(e) => { stop(e); onPause?.(); }} disabled={writing} aria-label={paused ? "Resume" : "Pause"} data-annotate="pause">
              {paused ? <PlayLine /> : <PauseLine />}
            </button>
            <button className="bar-key submit" onClick={(e) => { stop(e); onSubmit(); }} disabled={writing} aria-label="Stop" data-annotate="stop (return while recording)">
              <Stop size={22} />
            </button>
          </span>
        ) : (
          /* As wide as Cancel and the timer together, so the waveform sits in the middle. */
          <button className="bar-icon bar-side bar-pause" onClick={(e) => { stop(e); onPause?.(); }} disabled={writing} aria-label={paused ? "Resume" : "Pause"}>
            {paused ? <Play size={13} /> : <Pause size={13} />}
          </button>
        )}
      </div>
    );
  }
  return (
    <button className="dictation-bar" data-live={live} onClick={onMic} disabled={state === "writing"}
            data-annotate="dictation bar">
      {live ? <Meter phase={state === "recording" ? "recording" : "processing"} samples={samples} />
            : <><Mic size={20} /><span>Dictate</span><span className="server-dot" data-status={state === "error" ? "error" : "ok"} /></>}
    </button>
  );
}

function MicKey({ state, onMic }: KeyboardProps) {
  const recording = state === "recording";
  return (
    <button className="k2 fn mic" data-on={recording} onClick={onMic} disabled={state === "writing"}
            aria-label={recording ? "Stop dictation" : "Dictate with Operator"} data-annotate="dictation key">
      <span className="key-ink">
        {recording ? <Stop size={16} /> : <Mic size={22} />}
        <span className="server-dot" data-status={state === "error" ? "error" : "ok"}
              title={state === "error" ? "Operator server unreachable" : "Connected to the Operator server"} />
      </span>
    </button>
  );
}

/** The Mac overlay's waveform (mac/src/overlay), as wide as the space bar: the Mac's bar size,
 *  gap and motion with as many bars as fit inside 16 pt of padding (`wideBars.ts`); live bars while
 *  recording, a sweep of round dots while writing. */
function Meter({ phase, samples }: { phase: "recording" | "processing"; samples: Samples }) {
  const box = useRef<HTMLSpanElement>(null);
  const bars = useRef<(HTMLSpanElement | null)[]>([]);
  const [count, setCount] = useState(0);
  useEffect(() => {
    const el = box.current;
    if (!el) return;
    const fit = () => setCount(barsFor(el.clientWidth));
    fit();
    const observer = new ResizeObserver(fit);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);
  useEffect(() => (count ? animateWideBars(bars.current.slice(0, count), phase, samples) : undefined), [phase, samples, count]);
  return (
    <span className="voice-bars" ref={box} aria-hidden="true">
      {Array.from({ length: count }, (_, i) => <span key={i} ref={(el) => { bars.current[i] = el; }} />)}
    </span>
  );
}

function LetterKey({ label, hint, onPress }: { label: string; hint?: string; onPress: () => void }) {
  return (
    <button className="k2 letter" data-upper={label !== label.toLowerCase()} onClick={onPress} data-annotate={`key ${label}`}>
      {label}
      {hint && <span className="hint">{hint}</span>}
    </button>
  );
}

const ShiftIcon = ({ filled }: { filled: boolean }) => (
  <svg width="22" height="22" viewBox="0 0 24 24" fill={filled ? "currentColor" : "none"} stroke="currentColor" strokeWidth={1.7} strokeLinejoin="round" aria-hidden="true">
    <path d="M12 3.5 3.5 12.5H8v7.5h8v-7.5h4.5z" />
  </svg>
);

