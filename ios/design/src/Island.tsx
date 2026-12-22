// A browser simulator of the iPhone Live Activity waveform (Dynamic Island and lock screen), so
// the feel can be tuned with a real microphone without an iPhone build. The publisher is a port
// of RecordingLive.swift (src/island/engine.ts); the bars move as RecordingWidget.swift's
// LiveBars do (src/island/motion.ts). Open with ?island.
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { Source, Window } from "./island/audio";
import { swiftSnippet } from "./island/export";
import { session, type Bus } from "./island/session";
import {
  barCount, finalSettings, GLIDE_CURVES, islandRow, KNOB_ORDER, KNOBS, LoudnessWindows, pillRow, presetSettings,
  PRESET_NOTES, PRESETS, Publisher, RATES, STAGGER_MODES, rowHeight, rowHeights, rowWidth, sample, TalkingShape, VoiceMotion,
  type BarRow, type ContentState, type KnobName, type MotionSource, type OscillateLegs, type PresetName, type PublishEvent, type Settings, type StaggerMode,
} from "./island/engine";
import { MotionGroup, motionNow, type MotionDetail, type MotionOptions } from "./island/motion";
import { type ReferenceMotion, similarity } from "./island/reference";

const params = new URLSearchParams(location.search);

const STILL: ContentState = { paused: true, elapsed: 0, level: 0, bars: null, heightAnimation: 0.25, glide: "linear", springStiffness: 180,
  springDamping: 0.4, extraBounce: 0.5, oscillations: 3, oscillateLegs: "2n-1", stagger: 0, staggerMode: "centre", curveVariety: true,
  pluckAttack: 0.06, pluckRelease: 0.22, pluckRest: 0.35, compactSpan: 1, irregular: false, sequence: 0 };

/** Lock-screen geometry (iPhone 16 Pro Max, 440 pt wide): the activity is 408 pt wide with the
 *  widget's 12 pt padding; the row is 44 pt tall with 8 pt gaps; the wave pill takes what the
 *  cancel circle (44), the mic pill (64) and the stop pill (44 + 8 + 64) leave. */
const LOCK = { width: 408, padding: 12, height: 44, gap: 8, mic: 64 } as const;
const LOCK_PILL_WIDTH = LOCK.width - 2 * LOCK.padding - LOCK.height - LOCK.mic - (LOCK.height + LOCK.gap + LOCK.mic) - 3 * LOCK.gap;
/** `WavePill`: the bars sit inside `(height - 15) / 2` of horizontal padding. */
const LOCK_PILL_INSET = (LOCK.height - 15) / 2;
const LOCK_BARS = barCount(LOCK_PILL_WIDTH - 2 * LOCK_PILL_INSET);

/** Compact pill box: leading inset 12, five bars, the sensor area, the 46 pt timer, trailing inset 22. */
const COMPACT = { width: 12 + rowWidth(islandRow(22)) + 70 + 46 + 22, height: 37 } as const;
const LOCK_BOX = { width: LOCK.width, height: LOCK.height + 2 * LOCK.padding } as const;

/** Similarity window: 5 s of 20 ms samples of the centre bars. */
const SIMILARITY_SAMPLES = 250;
const SIMILARITY_STEP = 0.02;

const clock = (seconds: number) => { const whole = Math.max(0, Math.floor(seconds)); return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`; };

export function Island() {
  const [settings, setSettings] = useState<Settings>(() => {
    const preset = (params.get("preset") ?? "").replace(/^Mac(?=[A-D]$)/, "Mac ").replace(/^Pick(?=1$)/, "Pick ");
    const chosen = (PRESETS as readonly string[]).includes(preset) ? presetSettings(preset as PresetName) : finalSettings();
    if (params.get("uniform") === "0") chosen.engineUniform = false;
    return chosen;
  });
  const settingsRef = useRef(settings);
  settingsRef.current = settings;
  const [detail, setDetail] = useState<MotionDetail>(params.get("detail") === "phone" ? "phone" : "full");
  const [autoGain, setAutoGain] = useState(session.autoGain.on);
  session.autoGain.on = autoGain;
  const [source, setSource] = useState<Source>((["mic", "replay", "synthetic"].includes(params.get("source") ?? "") ? params.get("source") : "mic") as Source);
  const [running, setRunning] = useState(session.state.running);
  const [paused, setPaused] = useState(session.state.paused);
  const [error, setError] = useState<string | null>(null);
  const [, refresh] = useState(0);

  const { audio, bus, publisher, reference, referenceLevel } = session;
  bus.motion = { detail };
  publisher.settings = settings;
  const strip = useRef(session.strip);
  const stripCanvas = useRef<HTMLCanvasElement>(null);
  const flash = useRef<HTMLSpanElement>(null);
  const centres = useRef(session.centres);
  const [score, setScore] = useState({ r: 0, lag: 0 });
  const state = useRef(session.state);
  state.current.running = running;
  state.current.paused = paused;

  // The meter tick: every 20 ms the recorder's windows go in and the publisher may send.
  useEffect(() => {
    publisher.onSubmit = (event) => {
      strip.current.publishes.push(event);
      if (strip.current.publishes.length > 200) strip.current.publishes.shift();
      flash.current?.animate([{ opacity: 1, transform: "scale(1.4)" }, { opacity: 0.15, transform: "scale(1)" }], { duration: 180, fill: "forwards" });
      bus.emit(event.state);
    };
    // Mounting again (a Fast Refresh re-runs this effect) cancels the stop the last unmount scheduled.
    clearTimeout(session.unmountTimer);
    session.unmountTimer = 0;
    // The meter tick: every 20 ms the recorder's windows go in and the clock advances.
    const meter = setInterval(() => {
      const s = state.current;
      const now = audio.now();
      const raw = audio.drain();
      strip.current.windows.push(...raw);
      // Auto gain (slow): the loudest window of the last 10 s should reach 0.8 on the dB scale.
      const ag = session.autoGain;
      const audioNow = audio.audioNow();
      ag.peaks.push(...raw.map((w) => ({ end: w.end, rms: w.rms })));
      while (ag.peaks.length && ag.peaks[0].end < audioNow - 10) ag.peaks.shift();
      if (ag.on) {
        const loudest = ag.peaks.reduce((m, w) => Math.max(m, w.rms), 0);
        if (loudest > 0) {
          const wantedDb = LoudnessWindows.floorDB + 0.8 * (LoudnessWindows.fullDB - LoudnessWindows.floorDB);
          const target = Math.max(-30, Math.min(30, wantedDb - 20 * Math.log10(loudest)));
          ag.db += Math.max(-0.06, Math.min(0.06, target - ag.db)); // about 3 dB/s
        }
      } else {
        ag.db = 0;
      }
      const windows = ag.db === 0 ? raw : raw.map((w) => ({ end: w.end, rms: w.rms * 10 ** (ag.db / 20) }));
      if (strip.current.windows.length > 320) strip.current.windows.splice(0, strip.current.windows.length - 320);
      if (s.running) {
        if (!s.paused && s.lastTick) s.elapsed += Math.max(0, now - s.lastTick);
        s.lastTick = now;
        // The windows and their stale check live on the audio clock; the rest on performance.now().
        publisher.ingest(windows, s.paused, audio.audioNow());
        publisher.step(now, s.paused);
      }
      // The reference reads the newest window; both centre bars go into the similarity window.
      const latest = publisher.windows.newest(1)[0] ?? 0;
      referenceLevel.current = s.running && !s.paused ? latest / LoudnessWindows.scale : 0;
      const c = centres.current;
      c.reference.push(sample(reference.heights, Math.floor(LOCK_BARS / 2), LOCK_BARS));
      c.island.push(bus.lockGroup?.shown()[Math.floor(LOCK_BARS / 2)] ?? VoiceMotion.width);
      if (c.reference.length > SIMILARITY_SAMPLES) { c.reference.shift(); c.island.shift(); }
      drawStrip(stripCanvas.current, strip.current, publisher, settingsRef.current, audio.audioNow(), now);
    }, 20);
    // The publisher runs on a drift-corrected chain: slot k is at origin + k × interval on
    // performance.now(), so a late timer never shifts the next slot. `sync` sees the slot time.
    let timeout = 0;
    let slot = performance.now() / 1000;
    const publish = () => {
      const s = state.current;
      const interval = publisher.effectiveInterval;
      const now = performance.now() / 1000;
      slot += interval;
      if (slot < now - interval) slot = now; // the tab was hidden: start a new grid
      if (s.running) publisher.sync(s.paused, s.elapsed, slot, 0);
      timeout = window.setTimeout(publish, Math.max(0, (slot + publisher.effectiveInterval - performance.now() / 1000) * 1000));
    };
    timeout = window.setTimeout(publish, publisher.effectiveInterval * 1000);
    const ui = setInterval(() => {
      setScore(similarity(centres.current.reference, centres.current.island, SIMILARITY_STEP));
      refresh((n) => n + 1);
    }, 100);
    return () => {
      clearInterval(meter); clearTimeout(timeout); clearInterval(ui); publisher.onSubmit = null;
      // Leaving the page (not a Fast Refresh, which mounts again at once): stop the microphone,
      // so windows do not pile up unread and the capture does not run on in the background.
      session.unmountTimer = window.setTimeout(() => {
        session.unmountTimer = 0;
        const s = session.state;
        s.running = false; s.paused = false; s.elapsed = 0; s.lastTick = 0;
        publisher.reset();
        reference.reset();
        void audio.suspend();
      }, 0);
    };
  }, [audio, bus, publisher, reference]);

  const stop = useCallback(async () => {
    await audio.stop();
    publisher.reset();
    reference.reset();
    state.current.lastTick = 0;
    state.current.elapsed = 0;
    setRunning(false);
    setPaused(false);
    bus.emit({ ...STILL, paused: false, bars: TalkingShape.floor.map((h) => h * 8) });
  }, [audio, bus, publisher, reference]);

  const start = useCallback(async (which: Source) => {
    setError(null);
    try {
      await audio.stop();
      publisher.reset();
      state.current.elapsed = 0;
      state.current.lastTick = 0;
      audio.onEnded = () => { void stop(); };
      await audio.start(which);
      setPaused(false);
      setRunning(true);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
      setRunning(false);
    }
  }, [audio, publisher, stop]);

  useEffect(() => {
    if (params.get("autostart") && !session.state.running) void start(source);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const set = (name: KnobName, value: number) => setSettings((s) => ({ ...s, [name]: value }));
  const copy = (text: string) => { void navigator.clipboard?.writeText(text); };
  const newest = strip.current.windows[strip.current.windows.length - 1];
  const newestValue = newest ? LoudnessWindows.value(newest.rms) : 0;
  const peaks = publisher.recentPeaks;
  // Per-bar step variance of the lock row's published targets over the last 5 s.
  const stepStats = (() => {
    const recent = strip.current.publishes.filter((p) => audio.now() - p.now <= 5 && !p.state.paused);
    if (recent.length < 3) return null;
    const rows = recent.map((p) => rowHeights(pillRow(LOCK_BARS), p.state.bars, false));
    // Step variance per bar, as pt² and relative to the bar's own mean height above the dot
    // (the raw figure always peaks at the tallest centre bar; the relative one shows a bar that
    // fluctuates more than its neighbours).
    const stats = Array.from({ length: LOCK_BARS }, (_, i) => {
      const steps = rows.slice(1).map((r, k) => r[i] - rows[k][i]);
      const mean = steps.reduce((a, b) => a + b, 0) / steps.length;
      const variance = steps.reduce((a, b) => a + (b - mean) ** 2, 0) / steps.length;
      const height = rows.reduce((a, r) => a + r[i], 0) / rows.length - VoiceMotion.width;
      return { variance, relative: Math.sqrt(variance) / Math.max(1, height) };
    });
    const median = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)];
    const maxVar = Math.max(...stats.map((x) => x.variance));
    const maxRel = Math.max(...stats.map((x) => x.relative));
    return { max: maxVar, bar: stats.findIndex((x) => x.variance === maxVar), median: median(stats.map((x) => x.variance)),
      maxRel, relBar: stats.findIndex((x) => x.relative === maxRel), medianRel: median(stats.map((x) => x.relative)) };
  })();
  const rawPeak = session.autoGain.peaks.filter((w) => w.end >= audio.audioNow() - 1).reduce((m, w) => Math.max(m, w.rms), 0);
  const lastSecond = strip.current.publishes.filter((p) => !p.control && audio.now() - p.now <= 1).length;
  const track = audio.trackSettings;
  const trackText = track ? `EC ${track.echoCancellation ? "on" : "off"} · NS ${track.noiseSuppression ? "on" : "off"} · AGC ${track.autoGainControl ? "on" : "off"} · ${track.channelCount ?? "?"} ch · ${track.sampleRate ?? audio.ctx?.sampleRate ?? "?"} Hz`
    : audio.source ? `${audio.source} · ${audio.ctx?.sampleRate ?? "?"} Hz` : "–";
  const slowStage = settings.slowAfter ? (publisher.activitySent >= 2 * settings.refreshEvery ? "×4" : publisher.activitySent >= settings.refreshEvery ? "×2" : "×1") : "off";
  const visibleKnobs = KNOB_ORDER.filter((name) => (name !== "stiffness" && name !== "damping" || settings.glideCurve === "spring")
    && (name !== "extraBounce" || settings.glideCurve === "bouncy") && (name !== "oscillations" || settings.glideCurve === "oscillate")
    && (!name.startsWith("pluck") || settings.glideCurve === "pluck") && !name.startsWith("engine") && name !== "compactSpan"
    && (name !== "staggerMs" || settings.staggerMode !== "engine"));

  return (
    <div className="island-page">
      <p className="island-note">
        <strong>What this does not reproduce:</strong> iOS's real frame pacing (ActivityKit delivers each update to the widget host
        some tens of milliseconds late, and the lock screen may coalesce or drop updates), the per-activity redraw budget
        (on Polar the system stopped drawing an activity after about 600 updates; here the counter only shows where the slow-down
        would kick in), Always-On (bars stay still at reduced luminance), and the exact SwiftUI <code>repeatCount</code>
        semantics of the Oscillate curve (both readings are offered). "Phone-like" motion detail is an approximation
        (30 steps a second, oscillation legs under 60 ms merged), not a measurement. Audio is measured at the browser's sample rate, not 16 kHz.
      </p>

      <header className="island-toolbar">
        <Segmented options={["mic", "replay", "synthetic"]} labels={{ mic: "Microphone", replay: "Replay last mic run", synthetic: "Synthetic speech" }} value={source}
                   onChange={(v) => setSource(v as Source)} />
        {running ? <button className="btn primary" onClick={() => void stop()}>Stop</button>
                 : <button className="btn primary" onClick={() => void start(source)} disabled={source === "replay" && !audio.hasRecording}>Start</button>}
        <button className="btn" disabled={!running} onClick={() => setPaused((p) => !p)}>{paused ? "Resume" : "Pause"}</button>
        <button className="btn" onClick={() => publisher.reseed()}>Reseed</button>
        <span className="spacer" />
        <span className="label">Presets</span>
        {PRESETS.map((p) => <button key={p} className="btn" title={PRESET_NOTES[p]} onClick={() => setSettings(presetSettings(p))}>{p}</button>)}
        <button className="btn" onClick={() => setSettings(finalSettings())} title="Back to the page's defaults (Pick 1)">Reset</button>
        <span className="spacer" />
        <button className="btn" onClick={() => copy(swiftSnippet(settings))}>Copy settings as Swift</button>
      </header>
      {error && <p className="island-error">{error}</p>}
      <ul className="preset-notes">
        {PRESETS.map((p) => <li key={p}><b>{p}</b> {PRESET_NOTES[p]}</li>)}
      </ul>

      <div className="island-main">
        <div className="island-stage">
          <figure>
            <div className="wallpaper">
              <CompactIsland bus={bus} paused={paused} elapsed={state.current.elapsed} />
            </div>
            <figcaption>Dynamic Island, compact: 5 bars at 22 pt and the timer</figcaption>
          </figure>
          <figure>
            <div className="wallpaper">
              <LockRow bus={bus} paused={paused} elapsed={state.current.elapsed} primary />
            </div>
            <figcaption>Lock screen, iPhone 16 Pro Max: {LOCK_BARS} bars of 2.5 pt with 2.5 pt gaps in the {LOCK_PILL_WIDTH} pt pill</figcaption>
          </figure>
          <figure>
            <div className="wallpaper reference">
              <ReferencePill motion={reference} level={referenceLevel} />
            </div>
            <figcaption>Reference: VoiceMotion.swift (keyboard, app footer, Mac) at the display rate, same loudness, same pill</figcaption>
          </figure>
          <figure>
            <div className="wallpaper"><Zoom box={COMPACT}><CompactIsland bus={bus} paused={paused} elapsed={state.current.elapsed} /></Zoom></div>
            <figcaption>Compact, 2×</figcaption>
          </figure>
          <figure>
            <div className="wallpaper"><Zoom box={LOCK_BOX}><LockRow bus={bus} paused={paused} elapsed={state.current.elapsed} /></Zoom></div>
            <figcaption>Lock screen, 2×</figcaption>
          </figure>

          <section className="meters">
            <div className="meter-row">
              <div className="stat publish"><span className="label">Publish</span><b><span ref={flash} className="flash" />{lastSecond} in the last second</b></div>
              <Stat label="Raw mic peak (last second)" value={rawPeak > 0 ? `${(20 * Math.log10(rawPeak)).toFixed(0)} dBFS${session.autoGain.on ? ` · auto gain ${session.autoGain.db >= 0 ? "+" : ""}${session.autoGain.db.toFixed(0)} dB` : ""}` : "–"} />
              <Meter label="Loudness (25 ms)" value={newestValue} max={100} text={`${newestValue} · ${newest ? TalkingShape.decibels(newestValue).toFixed(0) : "–"} dB`} />
              <Meter label={`Speech level (0–${settings.levels})`} value={publisher.lastSpeech} max={settings.levels} text={String(publisher.lastSpeech)} />
              <Stat label="Published" value={String(publisher.publishedCount)} />
              <Stat label="Activity updates" value={`${publisher.activitySent} / slow after ${settings.refreshEvery}`} />
              <Stat label="Interval" value={`${Math.round(publisher.effectiveInterval * 1000)} ms (${slowStage})`} />
              <Stat label="Skipped: same shape" value={String(publisher.skippedSame)} />
              <Stat label="Budget waits" value={String(publisher.budgetWaitCount)} />
              <Stat label="Adaptive range" value={peaks.length >= 3 ? `${Math.min(...peaks).toFixed(0)}…${Math.max(...peaks).toFixed(0)} dB` : "–"} />
              <Stat label="Microphone track" value={trackText} />
              <Stat label="Per-bar step variance (5 s)" value={stepStats ? `max ${stepStats.max.toFixed(0)} (bar ${stepStats.bar}) · median ${stepStats.median.toFixed(0)} pt² · relative σ/h max ${stepStats.maxRel.toFixed(2)} (bar ${stepStats.relBar}) · median ${stepStats.medianRel.toFixed(2)}` : "–"} />
              <Stat label="Similarity to reference (centre bar, 5 s)" value={`r ${score.r.toFixed(2)} at ${score.lag >= 0 ? "+" : ""}${Math.round(score.lag * 1000)} ms${score.lag > 0 ? " (Island trails)" : score.lag < 0 ? " (Island leads)" : ""}`} />
            </div>
            <canvas ref={stripCanvas} className="strip" width={960} height={120} />
            <p className="hint">Raw 25 ms loudness, newest at the right (6 s). Dashed lines: speech threshold and loud level. Ticks on top: publishes, taller for a higher speech level; orange = control change.</p>
          </section>
        </div>

        <aside className="island-knobs">
          <h3>Publisher</h3>
          <label className="knob"><span>Rate</span>
            <select value={settings.rate} onChange={(e) => setSettings((s) => ({ ...s, rate: Number(e.target.value) }))}>
              {RATES.map((r) => <option key={r} value={r}>{r}/s</option>)}
            </select><b>{Math.round(1000 / settings.rate)} ms</b></label>
          <label className="knob" title="Talking: the seeded speech shape (build 23). Engine: VoiceMotion's bars driven by the loudness, as the Measured mode (build 21) snapshots them at publish time"><span>Motion source</span>
            <select value={settings.motionSource} onChange={(e) => setSettings((s) => ({ ...s, motionSource: e.target.value as MotionSource }))}>
              <option value="talking">Talking shape</option>
              <option value="engine">Engine (VoiceMotion state)</option>
            </select><b /></label>
          {settings.motionSource === "engine" && (<>
            <h3>Engine</h3>
            {(["engineGain", "engineContrast", "engineRelease", "engineAttack", "enginePeakMs", "engineSwing", "engineReversal", "engineEdge", "compactSpan"] as const).map((name) => (
              <KnobSlider key={name} knob={KNOBS[name]} value={settings[name]} onChange={(v) => set(name, v)} />
            ))}
            <Toggle label="Uniform bar dynamics" detail="Every bar: attack 30, release 12 × multiplier, instead of VoiceMotion's rates by bar % 4 (the delay taps and gains stay)" value={settings.engineUniform} onChange={(v) => setSettings((s) => ({ ...s, engineUniform: v }))} />
            <Toggle label="Floor cut" detail="Loudness below the speech threshold is 0 before the engine" value={settings.engineFloorCut} onChange={(v) => setSettings((s) => ({ ...s, engineFloorCut: v }))} />
          </>)}
          <Toggle label="Auto gain (slow)" detail="Simulator aid, not browser AGC: a slow gain so the loudest speech of the last 10 s reaches 0.8 on the dB scale (−19 dBFS); the raw peak readout stays raw" value={autoGain} onChange={setAutoGain} />
          <Toggle label="Adaptive level" detail="Grade against the range of the last ~3 s of speech" value={settings.adaptiveLevel} onChange={(v) => setSettings((s) => ({ ...s, adaptiveLevel: v }))} />
          <Toggle label="Slow after N" detail="Interval ×2 after N activity updates, ×4 after 2N" value={settings.slowAfter} onChange={(v) => setSettings((s) => ({ ...s, slowAfter: v }))} />
          <h3>Widget motion</h3>
          <label className="knob" title="Phone-like: bar motion in about 30 steps a second, oscillation legs under 60 ms merged. An approximation of how coarsely iOS seems to render, not a measurement."><span>Motion detail</span>
            <select value={detail} onChange={(e) => setDetail(e.target.value as MotionDetail)}>
              <option value="full">Full (browser)</option>
              <option value="phone">Phone-like (approximation)</option>
            </select><b /></label>
          <label className="knob"><span>Glide curve</span>
            <select value={settings.glideCurve} onChange={(e) => setSettings((s) => ({ ...s, glideCurve: e.target.value as Settings["glideCurve"] }))}>
              {GLIDE_CURVES.map((c) => <option key={c} value={c}>{c}</option>)}
            </select><b /></label>
          {settings.glideCurve === "oscillate" && (
            <label className="knob"><span>Oscillate legs</span>
              <select value={settings.oscillateLegs} onChange={(e) => setSettings((s) => ({ ...s, oscillateLegs: e.target.value as OscillateLegs }))}>
                <option value="2n-1">2n − 1 legs, ends on target</option>
                <option value="2n">2n legs, snap at the end</option>
              </select><b /></label>
          )}
          <label className="knob" title="Engine delays: bar i waits VoiceMotion's delay tap × 40 ms (taps resampled to the row), so the bars move apart as the engine's do"><span>Bar delays</span>
            <select value={settings.staggerMode} onChange={(e) => setSettings((s) => ({ ...s, staggerMode: e.target.value as StaggerMode }))}>
              {STAGGER_MODES.map((m) => <option key={m} value={m}>{m === "centre" ? "Stagger from the centre" : m === "first" ? "Stagger from the first bar" : "Engine delays (taps × 40 ms)"}</option>)}
            </select><b /></label>
          <Toggle label="Irregular motion" detail="Per bar and per update, from the data: one leg for jumps over 25 %, duration × 0.7…1.4 by the jump, the engine's delays, and a seeded ±30 ms phase jitter per update" value={settings.irregularMotion} onChange={(v) => setSettings((s) => ({ ...s, irregularMotion: v }))} />
          <Toggle label="Per-bar variety" detail="±20 % duration (and damping) per bar" value={settings.curveVariety} onChange={(v) => setSettings((s) => ({ ...s, curveVariety: v }))} />
          {visibleKnobs.map((name) => {
            const k = KNOBS[name];
            if (name === "speechDB") return [<h3 key="h">Talking shape</h3>, <KnobSlider key={name} knob={k} value={settings[name]} onChange={(v) => set(name, v)} />];
            return <KnobSlider key={name} knob={k} value={settings[name]} onChange={(v) => set(name, v)} />;
          })}
        </aside>
      </div>
    </div>
  );
}

// MARK: Mockups

/** The reference waveform in the lock pill geometry, stepped every frame as the app does. */
function ReferencePill({ motion, level }: { motion: ReferenceMotion; level: { current: number } }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const bars = Array.from(ref.current!.children) as HTMLElement[];
    let frame = 0;
    const tick = (now: number) => {
      const heights = motion.step(now / 1000, level.current);
      bars.forEach((bar, i) => { bar.style.height = `${Math.max(VoiceMotion.width, sample(heights, i, LOCK_BARS))}px`; });
      frame = requestAnimationFrame(tick);
    };
    frame = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(frame);
  }, [motion, level]);
  const row = pillRow(LOCK_BARS);
  return (
    <span className="wave-pill" style={{ width: LOCK_PILL_WIDTH, height: LOCK.height, padding: `0 ${LOCK_PILL_INSET}px` }}>
      <div ref={ref} className="bars" style={{ width: rowWidth(row), height: rowHeight(row), gap: row.gap }}>
        {Array.from({ length: LOCK_BARS }, (_, i) => <div key={i} className="bar" style={{ width: row.width, height: row.width, borderRadius: row.width / 2, opacity: 0.92 }} />)}
      </div>
    </span>
  );
}

/** A 2× view of a mockup that keeps its layout box (transforms take no space). */
function Zoom({ box, children }: { box: { width: number; height: number }; children: ReactNode }) {
  return <div style={{ width: box.width * 2, height: box.height * 2 }}><div className="zoomed">{children}</div></div>;
}

/** The compact Dynamic Island: `LiveBars(row: .island(height: 22))` leading, the timer trailing. */
function CompactIsland({ bus, paused, elapsed }: { bus: Bus; paused: boolean; elapsed: number }) {
  const row = useMemo(() => islandRow(22), []);
  return (
    <div className="di-pill">
      <Bars row={row} bus={bus} paused={paused} compact />
      <span className="di-sensor" />
      <span className="di-timer">{clock(elapsed)}</span>
    </div>
  );
}

/** `RecordingControls`: Cancel, the mic and duration, the wave pill, and Stop. */
function LockRow({ bus, paused, elapsed, primary = false }: { bus: Bus; paused: boolean; elapsed: number; primary?: boolean }) {
  const row = useMemo(() => pillRow(LOCK_BARS), []);
  return (
    <div className="lock-activity" style={{ width: LOCK.width, padding: LOCK.padding }}>
      <div className="lock-row" style={{ gap: LOCK.gap, height: LOCK.height }}>
        <span className="lock-ctl circle" style={{ width: LOCK.height, height: LOCK.height }}>
          <svg width="15" height="15" viewBox="0 0 15 15"><path d="M2.5 2.5l10 10M12.5 2.5l-10 10" stroke="#fff" strokeWidth="2" strokeLinecap="round" /></svg>
        </span>
        <span className="lock-ctl capsule mic" style={{ width: LOCK.mic, height: LOCK.height }}>
          <svg width="13" height="15" viewBox="0 0 13 15"><rect x="4" y="0.5" width="5" height="9" rx="2.5" fill="#fff" />
            <path d="M1.5 7a5 5 0 0 0 10 0" stroke="#fff" strokeWidth="1.3" fill="none" strokeLinecap="round" /><path d="M6.5 12v2.5" stroke="#fff" strokeWidth="1.3" strokeLinecap="round" />
            {paused && <path d="M1 1l11 13" stroke="#fff" strokeWidth="1.3" strokeLinecap="round" />}</svg>
          <span className="lock-timer">{clock(elapsed)}</span>
        </span>
        <span className="wave-pill" style={{ width: LOCK_PILL_WIDTH, height: LOCK.height, padding: `0 ${LOCK_PILL_INSET}px` }}>
          <Bars row={row} bus={bus} paused={paused} primary={primary} />
        </span>
        <span className="lock-ctl capsule stop" style={{ width: LOCK.height + LOCK.gap + LOCK.mic, height: LOCK.height }}><span className="square" /></span>
      </div>
    </div>
  );
}

/** One row of bars, moved by a MotionGroup as the published states arrive. */
function Bars({ row, bus, paused, primary = false, compact = false }: { row: BarRow; bus: Bus; paused: boolean; primary?: boolean; compact?: boolean }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const group = new MotionGroup();
    if (primary) bus.lockGroup = group;
    const elements = Array.from(ref.current!.children) as HTMLElement[];
    const latest = bus.latest;
    const span = (state: ContentState | null) => (compact ? state?.compactSpan ?? 1 : 1);
    group.attach(elements, rowHeights(row, latest?.bars ?? null, latest?.paused ?? false, span(latest)));
    const off = bus.subscribe((state) => {
      group.options = bus.motion;
      group.retarget(rowHeights(row, state.bars, state.paused, span(state)), state, motionNow());
    });
    return () => { off(); group.dispose(); if (bus.lockGroup === group) bus.lockGroup = null; };
  }, [row, bus, primary, compact]);
  return (
    <div ref={ref} className="bars" style={{ width: rowWidth(row), height: rowHeight(row), gap: row.gap }}>
      {Array.from({ length: row.count }, (_, i) => (
        <div key={i} className="bar" style={{ width: row.width, borderRadius: row.width / 2, opacity: paused ? 0.6 : 0.92 }} />
      ))}
    </div>
  );
}

// MARK: Meters and the strip

/** `audioNow` places the windows (audio clock), `now` the publish ticks (performance clock). */
function drawStrip(canvas: HTMLCanvasElement | null, data: { windows: Window[]; publishes: PublishEvent[] }, publisher: Publisher, settings: Settings, audioNow: number, now: number) {
  if (!canvas) return;
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  const { width, height } = canvas;
  const span = 6;
  const top = 14;
  ctx.clearRect(0, 0, width, height);
  ctx.fillStyle = "#141416";
  ctx.fillRect(0, top, width, height - top);
  const x = (t: number, reference: number) => width - (reference - t) / span * width;
  const y = (value: number) => top + (height - top) * (1 - value / 100);
  ctx.fillStyle = "#8e8e93";
  for (const w of data.windows) {
    const v = LoudnessWindows.value(w.rms);
    const px = x(w.end, audioNow);
    if (px < -4) continue;
    ctx.fillRect(px - 1.8, y(v), 3, height - y(v));
  }
  const line = (db: number, color: string) => {
    const v = (db - LoudnessWindows.floorDB) / (LoudnessWindows.fullDB - LoudnessWindows.floorDB) * 100;
    ctx.strokeStyle = color; ctx.setLineDash([4, 4]); ctx.beginPath(); ctx.moveTo(0, y(v)); ctx.lineTo(width, y(v)); ctx.stroke(); ctx.setLineDash([]);
  };
  line(settings.speechDB, "#5ac8fa");
  line(settings.loudDB, "#ff9f0a");
  for (const p of data.publishes) {
    const px = x(p.now, now);
    if (px < 0) continue;
    ctx.fillStyle = p.control ? "#ff9f0a" : "#fff";
    const h = 3 + (p.speech / Math.max(1, settings.levels)) * (top - 4);
    ctx.fillRect(px - 1, top - h, 2, h);
  }
  ctx.fillStyle = "#666";
  ctx.font = "10px -apple-system, system-ui";
  ctx.fillText(`interval ${Math.round(publisher.effectiveInterval * 1000)} ms`, 6, height - 6);
}

function Meter({ label, value, max, text }: { label: string; value: number; max: number; text: string }) {
  return (
    <div className="meter">
      <span className="label">{label}</span>
      <span className="track"><span className="fill" style={{ width: `${Math.min(100, value / max * 100)}%` }} /></span>
      <b>{text}</b>
    </div>
  );
}

function Stat({ label, value }: { label: string; value: string }) {
  return <div className="stat"><span className="label">{label}</span><b>{value}</b></div>;
}

function Toggle({ label, detail, value, onChange }: { label: string; detail: string; value: boolean; onChange: (v: boolean) => void }) {
  return (
    <label className="toggle" title={detail}>
      <input type="checkbox" checked={value} onChange={(e) => onChange(e.target.checked)} />
      <span>{label}</span>
    </label>
  );
}

function KnobSlider({ knob, value, onChange }: { knob: typeof KNOBS[KnobName]; value: number; onChange: (v: number) => void }) {
  const digits = knob.step < 1 ? 2 : 0;
  return (
    <label className="knob" title={knob.detail}>
      <span>{knob.title}</span>
      <input type="range" min={knob.min} max={knob.max} step={knob.step} value={value} onChange={(e) => onChange(Number(e.target.value))} />
      <b>{value.toFixed(digits)}{knob.unit}</b>
    </label>
  );
}

function Segmented({ options, value, labels, onChange }: { options: string[]; value: string; labels: Record<string, string>; onChange: (v: string) => void }) {
  return (
    <div className="segmented">
      {options.map((o) => <button key={o} data-active={o === value} onClick={() => onChange(o)}>{labels[o]}</button>)}
    </div>
  );
}

