import { useState } from "react";

/** The handle's place, measured (2026-10-04). Each mode shows the top of the keyboard at the real
 *  native metrics (Keyboard/KeyboardLayout.swift), with distances in points from iOS's sheet edge.
 *  "iOS margin" adds the ~17 pt that iOS sometimes leaves above the keyboard (after a globe switch,
 *  in Spotlight and T3), to show what moves. */
const M = {
  width: 440, side: 5, gap: 6, keyHeight: 48,
  sheetToKeys: 50.5, compactSheetToKeys: 25.5, wordsAt: 0.47,
  barTop: 15, barHeight: 52, barGap: 10, capsuleW: 36, capsuleH: 5,
};

type Mode = "full" | "compact" | "minimal";
const MODES: { mode: Mode; title: string; note: string }[] = [
  { mode: "full", title: "Full", note: "text fields with suggestions" },
  { mode: "compact", title: "Compact", note: "search, URL, email; autocorrect off" },
  { mode: "minimal", title: "Minimal", note: "dictation bar and one row" },
];

const params = new URLSearchParams(location.search);
const num = (key: string, fallback: number) => {
  const v = Number(params.get(key));
  return params.has(key) && Number.isFinite(v) ? v : fallback;
};

export function HandleSpec() {
  const [top, setTop] = useState(num("top", 17));
  const [band, setBand] = useState(num("band", 17));
  const [touch, setTouch] = useState(num("touch", 10));
  const [margin, setMargin] = useState(params.get("margin") === "17");
  const [guides, setGuides] = useState(params.get("guides") !== "off");
  const [showTouch, setShowTouch] = useState(params.get("touchArea") !== "off");
  const save = (key: string, value: string) => {
    const next = new URLSearchParams(location.search);
    next.set(key, value);
    history.replaceState(null, "", `?${next}`);
  };

  return (
    <div className="spec">
      <div className="spec-controls">
        <Slider label="Handle top" value={top} min={2} max={16} step={0.5} unit="pt" onChange={(v) => { setTop(v); save("top", String(v)); }} hint="built: 17" />
        <Slider label="Band" value={band} min={12} max={28} step={0.5} unit="pt" onChange={(v) => { setBand(v); save("band", String(v)); }} hint="built: 17" />
        <Slider label="Touch below band" value={touch} min={0} max={20} step={1} unit="pt" onChange={(v) => { setTouch(v); save("touch", String(v)); }} hint="built: 10" />
        <label className="spec-check"><input type="checkbox" checked={margin} onChange={(e) => { setMargin(e.target.checked); save("margin", e.target.checked ? "17" : "0"); }} />iOS margin (+17 pt)</label>
        <label className="spec-check"><input type="checkbox" checked={guides} onChange={(e) => { setGuides(e.target.checked); save("guides", e.target.checked ? "on" : "off"); }} />Guides</label>
        <label className="spec-check"><input type="checkbox" checked={showTouch} onChange={(e) => { setShowTouch(e.target.checked); save("touchArea", e.target.checked ? "on" : "off"); }} />Touch area</label>
      </div>
      <div className="spec-modes">
        {MODES.map(({ mode, title, note }) => (
          <figure key={mode} data-annotate={`handle spec: ${title}`}>
            <figcaption><strong>{title}</strong> {note}</figcaption>
            <Top mode={mode} top={top} band={band} touch={touch} margin={margin ? 17 : 0} guides={guides} showTouch={showTouch} />
          </figure>
        ))}
      </div>
    </div>
  );
}

function Top({ mode, top, band, touch, margin, guides, showTouch }: { mode: Mode; top: number; band: number; touch: number; margin: number; guides: boolean; showTouch: boolean }) {
  const contentTop = margin + band;        // where our layout starts below the band
  const handleY = margin + top;            // capsule top, from iOS's sheet edge
  const handleMid = handleY + M.capsuleH / 2;
  const touchBottom = margin + band + touch;
  const keysY = mode === "full" ? contentTop + M.sheetToKeys : mode === "compact" ? contentTop + M.compactSheetToKeys : 0;
  const wordsMid = contentTop + M.sheetToKeys * M.wordsAt;
  const barY = contentTop + M.barTop;
  const rowY = barY + M.barHeight + M.barGap;
  const firstY = mode === "minimal" ? barY : mode === "full" ? wordsMid - 11 : keysY;
  const height = (mode === "minimal" ? rowY : keysY) + M.keyHeight + 10;
  const inner = M.width - 2 * M.side;
  const keyW = (inner - 9 * M.gap) / 10;
  const below = firstY - (handleY + M.capsuleH);

  return (
    <div className="spec-top" style={{ height }}>
      {margin > 0 && <div className="spec-margin" style={{ height: margin }} data-annotate="iOS margin (not ours)"><span>iOS margin {margin} pt</span></div>}
      {showTouch && <div className="spec-touch" style={{ top: margin, height: touchBottom - margin }} data-annotate="handle touch area" />}
      <span className="spec-capsule" style={{ top: handleY, left: (M.width - M.capsuleW) / 2 }} data-annotate="handle" />
      {mode === "full" && (
        <div className="spec-words" style={{ top: wordsMid - 11 }}>
          <span>Ik</span><i /><span>Ja</span><i /><span>Hoi</span>
        </div>
      )}
      {mode === "minimal" ? (
        <>
          <div className="spec-bar" style={{ top: barY, left: M.side, width: inner, height: M.barHeight }}>Dictate<span className="server-dot" /></div>
          {[52, 52, inner - 4 * 52 - 64 - 4 * M.gap + 52, 52, 64].reduce<{ x: number; els: React.ReactElement[] }>((acc, w, i) => {
            acc.els.push(<span key={i} className="spec-key" style={{ top: rowY, left: acc.x, width: w }} />);
            acc.x += w + M.gap;
            return acc;
          }, { x: M.side, els: [] }).els}
        </>
      ) : (
        Array.from({ length: 10 }, (_, i) => (
          <span key={i} className="spec-key" style={{ top: keysY, left: M.side + i * (keyW + M.gap), width: keyW }}>{"qwertyuiop"[i]}</span>
        ))
      )}
      {guides && (
        <>
          <Dim x={12} from={0} to={handleY} label={`${fmt(handleY)} to handle`} />
          <Dim x={250} from={handleY + M.capsuleH} to={firstY} label={`${fmt(below)} to ${mode === "full" ? "words" : mode === "minimal" ? "bar" : "keys"}`} />
          {showTouch && <Dim x={M.width - 24} from={0} to={touchBottom} label={`touch ${fmt(touchBottom - margin)}`} right />}
          {mode === "full" && <Dim x={110} from={0} to={keysY} label={`${fmt(keysY)} to keys`} />}
          <span className="spec-mid" style={{ top: handleMid }} />
          {showTouch && touchBottom > firstY && <span className="spec-warn" style={{ top: firstY, height: touchBottom - firstY }} data-annotate="touch area overlaps" />}
        </>
      )}
    </div>
  );
}

function Dim({ x, from, to, label, right }: { x: number; from: number; to: number; label: string; right?: boolean }) {
  if (to - from < 0.5) return null;
  return (
    <span className={`spec-dim${right ? " right" : ""}`} style={{ left: x, top: from, height: to - from }}>
      <em>{label}</em>
    </span>
  );
}

function Slider({ label, value, min, max, step, unit, hint, onChange }: { label: string; value: number; min: number; max: number; step: number; unit: string; hint: string; onChange: (v: number) => void }) {
  return (
    <label className="spec-slider">
      <span>{label} <b>{value} {unit}</b> <small>{hint}</small></span>
      <input type="range" min={min} max={max} step={step} value={value} onChange={(e) => onChange(Number(e.target.value))} />
    </label>
  );
}

const fmt = (v: number) => `${Math.round(v * 10) / 10} pt`;
