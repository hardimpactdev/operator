import { controlTrial, onlinePlanner, withTrial } from "./routines/skills";
import { markActivity } from "./activity";
import { Component, useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { Settings2, Command, AudioLines, Bookmark, BookOpenText, Zap, Search, ListChecks } from "lucide-react";
import { languageDetector, models } from "./models";
import { productName } from "./product";
import { ApiWebsites } from "./ApiWebsites";
import { Onboarding } from "./Onboarding";
import { smallMemory } from "./defaults";
import { About } from "./About";
import { shortcutKeys, shortcutParts, shortcutSetting, defaultShortcut, parseShortcut, withMode, type Shortcut } from "./shortcut";
import { useShortcutRecorder } from "./shortcutRecorder";
import { DETECT_LANGUAGE } from "./languages";
import { storeRuns, savedRuns, dayLabel, words, type Run, type SpeechRoute } from "./transcripts";
import { AppsChooser, DictionaryEditor, type App } from "./DictionaryEditor";
import { dictionaryFile, dictionaryTerms, mergeDictionary, mergeSummary, readApps, termsIn, wordsFor, type DictionaryApps } from "./dictionary";
import { applyRemote, noteDeleted, notePut, pendingPutWords, readSync, track, type RemoteWord } from "./dictionarySync";
import { customTriggers } from "./routines/triggers";
import { printPlan, setCalibrationRecorder, type PrintMatch } from "./routines/calibration";
import { TranscriptList } from "./TranscriptList";
import { VoiceBars } from "./VoiceBars";
import { isCompoundOrControl, resolvePlan, type Inventory } from "./routines/plan";
import { SequenceExecutor } from "./routines/executor";
import { commandInventory, executeNative } from "./routines/native";
import { newRun, saveRun, completeRun, readHistory, writeHistory, type CommandRun } from "./routines/history";
import { CommandHistory } from "./routines/CommandHistory";
import { SavedCommands, type RoutineTest } from "./routines/RoutineSettings";
import { InventoryPanel } from "./routines/InventoryPanel";
import { Disclosure, Group, Progress, Row, StatusIcon } from "./ui";
import { prepareRoutine, type Planner } from "./routines/prepare";
import { alternativeCounts, noCleanupCounts, postProcessingStatus, runCleanup, type CleanupAlternatives, type CleanupCounts, type CleanupDecision, type CleanupEdit, type CleanupState, type PostProcessing } from "./postProcessing";
import { hasRoutineName, recordRoutineOutcome, routines } from "./routines/store";
import { guessPlatform, noServer, serverCommand, serverReady, serverStatusText, serverTestRows, storedServer, type RunServer, type ServerSettings, type ServerStatus, type ServerTestResult } from "./server";
type Status =
  | "idle"
  | "ready"
  | "loading"
  | "arming"
  | "recording"
  | "transcribing";
/** A finished recording: `samples` long, kept in memory by operator-native and the speech worker
 * under the request ID until released. */
type Audio = { samples?: number; context?: string; contextSource?: string; speechEnd?: number };
type Microphone = { uid: string; name: string; bluetooth: boolean };
type ContextInfo = { tokens: number; promptTokens: number; reason: string; text?: string; prompt?: string; source?: string; capturedText?: string };
type View = {
  selected: string;
  loaded?: string;
  status: Status;
  message: string;
  error: string;
  language: string;
  runs: Run[];
  autoPaste: boolean;
  recordingSounds: boolean;
  microphone: string;
  microphoneName: string;
  microphones: Microphone[];
  defaultMicrophone: string;
  lastInputDevice?: { name: string; bluetooth: boolean; fellBack: boolean };
  pauseTranscription: boolean;
  /** Operator: Settings → General → Stream text. Off shows nothing until the paste at the end. */
  streamText: boolean;
  /** Qwen rewrites each sentence instead of only deciding Dictionary terms. */
  rewrite: boolean;
  /** Qwen also lays out paragraphs and lists (on the Operator server, with rewrite): never,
   *  only when dictating in `layoutApps`, or always. */
  layout: LayoutMode;
  layoutApps: App[];
  /** Words so far while recording, when Stream text is on. */
  liveText: string;
  pausePreparedSeconds: number;
  lastPauseTranscription?: { segments: number; preparedSeconds: number; remainingSeconds?: number };
  /** Operator: the last dictation's language route (`/status` lastRoute). */
  lastRoute?: SpeechRoute;
  dictionary: string;
  dictionaryApps: DictionaryApps;
  dictionaryEnabled: boolean;
  voiceCommands: boolean;
  lastNavigation?: string;
  /** When the last recording was cancelled (Escape, the menu or `POST /dictate/cancel`), ms since 1970; in /status. */
  cancelledAt?: number;
  lastNavigationContext?: Record<string, unknown>;
  screenContext: boolean;
  lastScreenContext?: ContextInfo;
  permissions: { screenCapture: boolean; microphone: boolean; accessibility: boolean; hotkey: boolean; secureInput: boolean };
  /** 0–1 while the speech worker downloads the model (first launch), else undefined. */
  downloadProgress?: number;
  /** The dictation shortcut (src/shortcut.ts). */
  shortcut: Shortcut;
  /** A helper that kept stopping; Retry starts it again (src-tauri/src/supervisor.rs). */
  workerFailed?: { engine: "native" | "speech"; message: string };
  /** Model cleanup of dictation (Settings → Post-processing) and the worker's model state. */
  postProcessing: PostProcessing;
  /** Settings → Post-processing → Use Whisper's alternatives: the model may pick Whisper's runner-up
   * word where Whisper was unsure. On by default. */
  whisperAlternatives: boolean;
  /** Operator: the Dictionary term fix (whisper/Sources/OperatorWhisper/Text/TermFix.swift), always on. */
  termFix: boolean;
  /** Operator: the language detector sent with `load`, always "whisper". */
  languageDetector: string;
  cleanupState?: CleanupState;
  /** Operator: Settings → Operator server, and the worker's connection state. */
  server: ServerSettings;
  serverStatus?: ServerStatus;
  /** Settings → Operator server → Test connection: the running test, then its result. */
  serverTest?: { requestId: string; result?: ServerTestResult };
  /** This Mac's memory (system_info), for the post-processing default and hints. */
  memoryBytes?: number;
  cleanupCounts: CleanupCounts;
};
type Event = {
  type: string;
  engine: "native" | "speech";
  model?: string;
  /** Operator: the language detector `loaded` reports. */
  detector?: string;
  message?: string;
  text?: string;
  seconds?: number;
  duration?: number;
  recorded?: boolean;
  context?: string;
  contextSource?: string;
  navigationContext?: Record<string, unknown>;
  screenContext?: ContextInfo;
  gesture?: string;
  requestId?: string;
  endSeconds?: number;
  cutSample?: number;
  /** Operator: operator-native cut at a short gap between sentences (SentenceRule), not a pause. */
  sentenceCut?: boolean;
  speechEnd?: number;
  preparedSeconds?: number;
  segments?: number;
  percent?: number;
  samples?: number;
  pauseTranscription?: { segments: number; preparedSeconds: number; remainingSeconds?: number };
  language?: string;
  screenCapture?: boolean;
  microphone?: boolean;
  accessibility?: boolean;
  hotkey?: boolean;
  secureInput?: boolean;
  devices?: Microphone[];
  defaultUid?: string;
  inputDevice?: { name: string; bluetooth: boolean; fellBack: boolean };
  /** `exited`: whether the supervisor restarts the helper. */
  restarting?: boolean;
  /** Operator: the Dictionary term fix's replacements. */
  termFix?: { heard: string; term: string }[];
  /** Operator: a command recording's closest calibrated target by sound (routines/calibration.ts). */
  prints?: PrintMatch;
  /** Operator: the language route of a result. */
  route?: SpeechRoute;
  /** `serverStatus`: the Operator server connection (src/server.ts); a result's `server`: where its calls ran. */
  state?: ServerStatus["state"];
  name?: string;
  address?: string;
  latency?: number;
  error?: string;
  server?: RunServer;
  /** `serverTest`: each address and the GPU call (ServerTestResult). */
  addresses?: ServerTestResult["addresses"];
  gpu?: ServerTestResult["gpu"];
  /** Post-processing of a result: what happened, and the text before it when it was cleaned. */
  cleanup?: { model: string; status: string; original?: string; seconds?: number; stopSeconds?: number; alternatives?: CleanupAlternatives; stopStatus?: string; edits?: CleanupEdit[]; decisions?: CleanupDecision[] };
};
const desktop = isTauri();
/** A dictation cancelled after this many seconds of recording is transcribed into the history. */
const KEEP_CANCELLED_SECONDS = 20;
/** A calibration take (Operator) stops by itself after this long: a command name fits easily. */
const CALIBRATION_SECONDS = 3;
/** Speech worker restarts one dictation survives (operator-native keeps its audio meanwhile). */
const MAX_SPEECH_RESTARTS = 3;
function noTranscriptions(shortcut: Shortcut) {
  const parts = shortcutParts(shortcut);
  return <div className="empty-state"><span className="empty-icon"><AudioLines size={22} strokeWidth={1.8}/></span><h2>No transcriptions yet</h2><p>{parts ? <>{parts.start} <kbd>{parts.key}</kbd> in any app to start dictating.<br/>{parts.finish}</> : <>Choose a dictation shortcut in Settings to start dictating.</>}</p></div>;
}
/** Keeps a rendering error in one section from blanking the window and unmounting App, the
 *  dictation coordinator. The section body remounts (and retries) when another section is chosen. */
class SectionBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  render() { return this.state.failed ? <p className="notice" role="alert">This section could not be shown. Choose another section, then come back.</p> : this.props.children; }
}
type Section = "setup" | "transcriptions" | "commands" | "saved" | "dictionary" | "triggers" | "settings";
/** Operator: the language of the newest dictation (not a command), for a detector that is
 *  unsure at the stop. */
function previousLanguage(runs: Run[]) {
  const language = runs.find(run => run.mode !== "routine" && run.language && run.language !== "auto")?.language;
  return language || undefined;
}
type LayoutMode = "off" | "apps" | "everywhere";
/** Operator's Paragraphs and lists: in Mail and WhatsApp unless chosen otherwise,
 *  where layout matters; dictations to agents gain nothing from it. */
const defaultLayoutApps: App[] = [{ id: "com.apple.mail", name: "Mail" }, { id: "net.whatsapp.WhatsApp", name: "WhatsApp" }];
function storedLayout(): LayoutMode {
  try {
    const value: unknown = JSON.parse(localStorage.getItem("operator.layout") ?? "null");
    // The former switch: on is everywhere, off is off.
    if (value === true || value === "everywhere") return "everywhere";
    if (value === false || value === "off") return "off";
  } catch { /* unreadable: the default */ }
  return "apps";
}
function readLayoutApps(): App[] {
  try {
    const value: unknown = JSON.parse(localStorage.getItem("operator.layoutApps") ?? "null");
    if (Array.isArray(value)) return value.filter((app): app is App => typeof app?.id === "string" && typeof app?.name === "string");
  } catch { /* unreadable: the default */ }
  return defaultLayoutApps;
}
/** Whether this dictation gets the layout pass: Sentence rewrite on, and the setting covers the app it goes to. */
function wantsLayout(context: Record<string, unknown> | undefined, view: { rewrite: boolean; layout: LayoutMode; layoutApps: App[] }) {
  if (!view.rewrite || view.layout === "off") return false;
  if (view.layout === "everywhere") return true;
  const { appId } = recordingPlace(context);
  return !!appId && view.layoutApps.some(app => app.id === appId);
}
/** Operator: the app being dictated into, for Qwen's Dictionary decisions (whisper Text/TermDecision.swift):
 * what macOS says about it (bundle ID, category, window title) and the Dictionary words scoped to it. */
function decisionApp(context: Record<string, unknown> | undefined, view: { dictionary: string; dictionaryApps: DictionaryApps; dictionaryEnabled: boolean }) {
  const { appId, appName } = recordingPlace(context);
  if (!appId || !appName) return {};
  const text = (value: unknown) => typeof value === "string" ? value : "";
  return { app: { name: appName, id: appId, category: text(context?.appCategory), title: text(context?.pageTitle) },
    appTerms: view.dictionaryEnabled ? termsIn(view.dictionary, view.dictionaryApps, appId) : [] };
}
/** App (and browser page) focused when recording started, for transcript context. Operator itself is never a destination. */
function recordingPlace(context?: Record<string, unknown>): Pick<Run, "appId" | "appName" | "place"> {
  const appId = typeof context?.appId === "string" && context.appId && !context.appId.startsWith("com.nckrtl.operator") ? context.appId : undefined;
  if (!appId) return {};
  const appName = typeof context?.appName === "string" && context.appName ? context.appName : undefined;
  const place = context?.browser === true && typeof context.pageTitle === "string" && context.pageTitle.trim() ? context.pageTitle.trim().slice(0, 120) : undefined;
  return { appId, appName, place };
}
/** A stored setting, or the fallback when it is missing, unreadable or of another type than the
 *  fallback (a damaged value must not break the window at launch). */
function read<T>(key: string, fallback: T): T {
  try {
    const value = JSON.parse(localStorage.getItem(key) || "null");
    if (value === null || value === undefined) return fallback;
    return fallback === null || typeof value === typeof fallback ? value : fallback;
  } catch {
    return fallback;
  }
}
export default function App() {
  // No settings for the speech stack: Cohere
  // Transcribe with Whisper Turbo detecting the language, always paste, pause transcription, the
  // Dictionary term fix and Qwen3.5 4B (not on 8 GB Macs, see the system_info effect). Stored
  // values from older builds are ignored.
  const [view, setView] = useState<View>(() => ({
    selected: models[0].id,
    status: "idle",
    message: "Ready when you are.",
    error: "",
    language: DETECT_LANGUAGE,
    runs: storeRuns(savedRuns()),
    autoPaste: true,
    recordingSounds: read("operator.recordingSounds", true),
    microphone: read("operator.microphone", ""),
    microphoneName: read("operator.microphoneName", ""),
    microphones: [],
    defaultMicrophone: "",
    pauseTranscription: true,
    // Off: words appear when the dictation stops.
    streamText: read("operator.streamText", false),
    rewrite: read("operator.rewrite", true),
    layout: storedLayout(),
    layoutApps: readLayoutApps(),
    liveText: "",
    pausePreparedSeconds: 0,
    dictionary: read("operator.dictionary", ""),
    dictionaryApps: readApps(read("operator.dictionaryApps", null)),
    dictionaryEnabled: read("operator.dictionaryEnabled", true),
    // Voice commands share Operator with dictation; preserve the saved setting.
    voiceCommands: read("operator.voiceCommands", true),
    screenContext: read("operator.screenContext", false),
    permissions: { screenCapture: false, microphone: false, accessibility: false, hotkey: false, secureInput: false },
    shortcut: shortcutSetting(read("operator.shortcut", defaultShortcut)),
    postProcessing: "qwen35-4b" as PostProcessing,
    whisperAlternatives: false,
    termFix: true,
    languageDetector,
    cleanupCounts: noCleanupCounts,
    server: { ...noServer, ...read<Partial<ServerSettings>>("operator.server", {}) },
  }));
  const ref = useRef(view);
  const modelLoading = useRef(false);
  const waitingAudio = useRef<Audio | null>(null);
  const pauseInFlight = useRef<string | null>(null);
  /** Operator: the newest pause hint while one is in flight (sent when it is ready). */
  const pauseWaiting = useRef<Event | null>(null);
  const stopAfterArm = useRef(false);
  const recordingSession = useRef(false);
  const sequence = useRef<SequenceExecutor | null>(new SequenceExecutor());
  const activeCommand = useRef<CommandRun | null>(null);
  const [apiError, setApiError] = useState<string | null>(null);
  const pastePending = useRef<string | null>(null);
  const completionWaiters = useRef(new Map<string, ReturnType<typeof setTimeout>>());
  function finishWaiters(result: Record<string, unknown>) {
    // Every path that ends a recording without a result (error, cancel) ends a calibration take too.
    endCalibration(undefined, typeof result.error === "string" ? result.error : "Recording ended");
    for (const [id, timer] of completionWaiters.current) {
      clearTimeout(timer);
      void invoke("control_reply", { id, result });
    }
    completionWaiters.current.clear();
  }
  const pending = useRef<{
    id: string;
    paste: boolean;
    navigate?: boolean;
    /** Finished with Return: Return is pressed once the paste lands (operator-native). */
    submit?: boolean;
    navigationContext?: Record<string, unknown>;
    resultHandled?: boolean;
    pauseTranscription?: boolean;
    pauseFailed?: boolean;
    /** The cleanup model for this dictation (never for commands). */
    postProcessing?: PostProcessing;
    /** Give the cleanup model Whisper's alternatives (with postProcessing only). */
    alternatives?: boolean;
    /** Operator: the Dictionary term fix (dictation only). */
    termFix?: boolean;
    dictionary?: string[];
    language: string;
    /** The recording being transcribed, to send again after a speech worker restart. */
    audio?: Audio;
    /** How often the speech worker restarted during this job; operator-native keeps the recording,
     *  so it survives up to MAX_SPEECH_RESTARTS restarts (the supervisor gives up after four stops
     *  in 60 s anyway). */
    restarts?: number;
    /** When operator-native reported the recording (Date.now()): a long one is kept when cancelled. */
    recordingAt?: number;
    /** Cancelled after KEEP_CANCELLED_SECONDS: transcribed into the history, not pasted. */
    keptCancelled?: boolean;
    /** Operator: a calibration take; the transcript goes to the Calibrate screen only. */
    calibrate?: boolean;
    /** A calibration take for a target: the speech worker stores its print in command-prints/<this folder>. */
    keepPrint?: string;
  } | null>(null);
  // Calibration (Operator, routines/calibration.ts): one take at a time, answered by its result.
  const calibration = useRef<{ id: string; resolve: (text: string) => void; reject: (error: Error) => void; timer: ReturnType<typeof setTimeout> } | null>(null);
  function endCalibration(text?: string, error?: string) {
    const take = calibration.current;
    if (!take) return;
    calibration.current = null;
    clearTimeout(take.timer);
    if (error !== undefined) take.reject(new Error(error)); else take.resolve(text ?? "");
  }
  /** Records one take with the command path's speech settings (no pause transcription, cleanup or
   *  term fix), so it is heard as a command would be; it is never routed, pasted or kept. */
  function recordCalibration(keepPrint: string): Promise<string> {
    const current = ref.current;
    if (calibration.current || !["idle", "ready", "loading"].includes(current.status)) return Promise.reject(new Error("Finish the active recording first."));
    if (current.loaded !== current.selected && !modelLoading.current) void load();
    const id = crypto.randomUUID();
    recordingSession.current = true;
    void send("native", { action: "feedback", state: "arming" });
    pending.current = { id, paste: false, calibrate: true, keepPrint, language: current.language, pauseTranscription: false,
      dictionary: current.dictionaryEnabled ? wordsFor(current.dictionary, current.dictionaryApps) : [] };
    pauseInFlight.current = null;
    pauseWaiting.current = null;
    stopAfterArm.current = false;
    patch({ status: "arming", error: "", message: "Calibrating: say the command after the beep", pausePreparedSeconds: 0 });
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { if (pending.current?.id === id) stopRecording(); }, CALIBRATION_SECONDS * 1000);
      calibration.current = { id, resolve, reject, timer };
      void send("native", { action: "record", sounds: true, microphone: current.microphone, screenContext: false, pauseTranscription: false, requestId: id });
    });
  }
  const calibrationHandlers = useRef({ record: recordCalibration, stop: () => {} });
  calibrationHandlers.current = { record: recordCalibration, stop: () => { if (pending.current?.calibrate) stopRecording(); } };
  useEffect(() => {
    setCalibrationRecorder({ record: target => calibrationHandlers.current.record(target), stop: () => calibrationHandlers.current.stop() });
    return () => setCalibrationRecorder(undefined);
  }, []);
  // Saved commands' Run button (Operator).
  const testRoutine: RoutineTest | undefined = async (run, _inventory, routine) => {
    if (pending.current || ["arming", "recording", "transcribing"].includes(ref.current.status)) throw new Error("Finish the active recording or command first");
    if (!run.plan) throw new Error("Preview a supported plan first");
    const started = performance.now();
    pending.current = { id: run.id, paste: false, navigate: true, resultHandled: true, language: ref.current.language };
    activeCommand.current = run; saveRun(run);
    markActivity("routines");
    recordingSession.current = true;
    void send("native", { action: "feedback", state: "transcribing" });
    patch({status:"transcribing",message:"Running command…"});
    try {
      const inventory = withTrial(await invoke<Inventory>("routine_inventory"));
      if (pending.current?.id !== run.id) return;
      const result = await sequence.current!.run(run.id,run.plan,inventory,run.context,executeNative,record=>{
        run.steps=[...run.steps.filter(s=>s.id!==record.id),record];saveRun(run);
      });
      completeRun(run,result);run.milliseconds=Math.round(performance.now()-started);saveRun(run);
      if (routine) { try { recordRoutineOutcome(routine.id,routine.version,run); } catch { run.message += " (Could not save command statistics)";saveRun(run); } }
      if (pending.current?.id===run.id) patch({message:run.message,lastNavigation:`${run.status}: ${run.message}`});
    } catch(error) { run.status="failed";run.message=String(error);saveRun(run);throw error; }
    finally { if (pending.current?.id===run.id) {pending.current=null;activeCommand.current=null;recordingSession.current=false;void send("native", {action:"feedback",state:run.status === "failed" ? "error" : "complete"});patch({status:ref.current.loaded?"ready":"idle"});} }
  };
  const [routineRunIds,setRoutineRunIds] = useState(() => new Set(readHistory().map(run=>run.id)));
  useEffect(() => {
    const refresh = () => setRoutineRunIds(new Set(readHistory().map(run=>run.id)));
    const storage = (event:StorageEvent) => {if(event.key === "operator.commandHistory.v1" || event.key === null)refresh();};
    window.addEventListener("operator-command-history",refresh);window.addEventListener("storage",storage);
    return () => {window.removeEventListener("operator-command-history",refresh);window.removeEventListener("storage",storage);};
  },[]);
  // Saved command and trigger counts for the sidebar, re-read only when they change.
  const [savedCounts, setSavedCounts] = useState(() => ({ routines: routines().length, triggers: customTriggers().length }));
  useEffect(() => {
    const refresh = () => setSavedCounts({ routines: routines().length, triggers: customTriggers().length });
    const storage = (event: StorageEvent) => { if (event.key === null || event.key === "operator.routines.v1" || event.key === "operator.customTriggers.v1") refresh(); };
    window.addEventListener("operator-routines", refresh); window.addEventListener("operator-triggers", refresh); window.addEventListener("storage", storage);
    return () => { window.removeEventListener("operator-routines", refresh); window.removeEventListener("operator-triggers", refresh); window.removeEventListener("storage", storage); };
  }, []);
  // First-run setup (src/Onboarding.tsx): until it is finished or skipped, for installs without transcripts.
  const [setupSince] = useState(() => Date.now());
  const [setup, setSetup] = useState(() => !read("operator.onboarded", false) && savedRuns().length === 0);
  function finishSetup() {
    localStorage.setItem("operator.onboarded", "true");
    setSetup(false);
    setSection("transcriptions");
  }
  const [section, setSection] = useState<Section>(() => setup ? "setup" : "transcriptions");
  const details = section === "settings";
  const [query, setQuery] = useState("");
  const [scrolled, setScrolled] = useState(false);
  const search = useRef<HTMLInputElement>(null);
  /** Dictionary → Import's file picker, and the last export/import outcome. */
  const dictionaryPicker = useRef<HTMLInputElement>(null);
  const [dictionaryNote, setDictionaryNote] = useState("");
  useEffect(() => {
    // ⌘, opens Settings (standard macOS shortcut); the menu-bar panel's "Settings…" arrives as an event.
    const onKey = (event: KeyboardEvent) => {
      if (event.metaKey && event.key === ",") { event.preventDefault(); setSection("settings"); }
      if (event.metaKey && event.key.toLowerCase() === "f") { event.preventDefault(); setSection("transcriptions"); setTimeout(() => search.current?.focus()); }
    };
    window.addEventListener("keydown", onKey);
    let stop: (() => void) | undefined; let disposed = false;
    if (desktop) void listen("open-settings", () => setSection("settings")).then(unlisten => { if (disposed) unlisten(); else stop = unlisten; });
    return () => { disposed = true; stop?.(); window.removeEventListener("keydown", onKey); };
  }, []);
  const [apiEnabled, setApiEnabled] = useState(false);
  const [apiUrl, setApiUrl] = useState(`http://127.0.0.1:${12321}`);
  /** Settings → Local API → Port: the field's text, and why the last change failed. */
  const [portDraft, setPortDraft] = useState(apiUrl.split(":").pop()!);
  const [portError, setPortError] = useState("");
  const [defaultPort, setDefaultPort] = useState(12321);
  const [apiSaving, setApiSaving] = useState(false);
  function patch(change: Partial<View>) {
    ref.current = { ...ref.current, ...change };
    setView(ref.current);
  }
  const busy = [
    "loading",
    "arming",
    "recording",
    "transcribing",
  ].includes(view.status);
  async function send(
    engine: "native" | "speech",
    command: Record<string, unknown>,
  ) {
    if (!desktop) {
      patch({
        error:
          "Open the Operator app to use your microphone. This preview cannot record.",
        status: "idle",
      });
      return false;
    }
    try {
      await invoke("send", { engine, command });
      return true;
    } catch (error) {
      pending.current = null;
      waitingAudio.current = null;
      if (engine !== "native" && ["arming", "recording"].includes(ref.current.status))
        void send("native", { action: "cancel", reason: `could not reach the ${engine === "speech" ? "speech engine" : "helper"}` });
      finishWaiters({ code: 500, error: String(error), pasted: false });
      if (recordingSession.current) {
        recordingSession.current = false;
        // Avoid retrying a failed native worker just to show its error overlay.
        if (engine !== "native")
          void send("native", { action: "feedback", state: "error" });
      }
      patch({
        error: String(error),
        status: ref.current.loaded === ref.current.selected ? "ready" : "idle",
      });
      return false;
    }
  }
  async function load() {
    if (modelLoading.current) return;
    modelLoading.current = true;
    const current = ref.current;
    const chosen = models.find((m) => m.id === current.selected)!;
    // A worker restart during a recording or transcription reloads without changing the state.
    const idle = ["idle", "ready", "loading"].includes(current.status);
    patch({
      ...(idle ? { status: "loading" as const, message: `Preparing ${chosen.name}…`, error: "" } : {}),
      loaded: undefined,
      downloadProgress: undefined,
    });
    // Whisper Turbo loads with it to detect the language.
    if (!await send(chosen.engine, { action: "load", model: chosen.id, detector: current.languageDetector, server: serverCommand(current.server) })) {
      modelLoading.current = false;
      return;
    }
    // A (re)started speech worker has no cleanup model yet. The setting as it is now: the
    // system_info effect may have turned it off during the await (8 GB Macs).
    if (ref.current.postProcessing !== "none") void loadCleanup(ref.current.postProcessing);
  }
  async function loadCleanup(model: PostProcessing, rewrite = ref.current.rewrite) {
    if (model === "none") {
      patch({ cleanupState: undefined });
      await send("speech", { action: "unloadCleanup" });
      return;
    }
    if (ref.current.cleanupState?.model !== model || ref.current.cleanupState.state === "error")
      patch({ cleanupState: { model, state: "loading" } });
    // Operator: Qwen's Dictionary decisions also read the dictation's earlier sentences (threshold 0.5),
    // or Qwen rewrites each sentence (Sentence rewrite).
    await send("speech", { action: "loadCleanup", model, decisionContext: true, rewrite });
  }
  // `hotkeyRequest`: the event tap already sent `record` with this ID (src-tauri/src/activation.rs).
  async function start(fromHotkey = false, paste?: boolean, allowNavigation = false, hotkeyRequest?: string) {
    const current = ref.current;
    if (!["idle", "ready", "loading"].includes(current.status)) {
      if (hotkeyRequest) void send("native", { action: "cancel", requestId: hotkeyRequest });
      return;
    }
    if (current.loaded !== current.selected && !modelLoading.current) void load();
    recordingSession.current = true;
    if (!hotkeyRequest) void send("native", { action: "feedback", state: "arming" });
    pending.current = {
      id: hotkeyRequest ?? crypto.randomUUID(),
      paste: fromHotkey && (paste ?? current.autoPaste),
      navigate: fromHotkey && allowNavigation && current.voiceCommands,
      language: current.language,
    };
    pending.current.pauseTranscription = current.pauseTranscription && !pending.current.navigate;
    if (!pending.current.navigate && current.postProcessing !== "none") {
      pending.current.postProcessing = current.postProcessing;
      pending.current.alternatives = current.whisperAlternatives;
    }
    if (!pending.current.navigate && current.termFix) pending.current.termFix = true;
    // Global words until the recording event names the app.
    pending.current.dictionary = current.dictionaryEnabled ? wordsFor(current.dictionary, current.dictionaryApps) : [];
    pauseInFlight.current = null;
    pauseWaiting.current = null;
    // The menu-bar panel's Transcriptions/Commands view follows the last activity (Operator).
    markActivity(pending.current.navigate ? "routines" : "transcriptions");
    patch({
      status: "arming",
      error: "",
      message: "Opening microphone…",
      pausePreparedSeconds: 0,
    });
    stopAfterArm.current = false;
    if (hotkeyRequest) return;
    await send("native", { action: "record", sounds: current.recordingSounds, microphone: current.microphone, screenContext: current.screenContext, pauseTranscription: pending.current.pauseTranscription, requestId: pending.current.id });
  }
  function stopRecording() {
    if (ref.current.status === "arming") {
      stopAfterArm.current = true;
    } else if (ref.current.status === "recording") {
      patch({ status: "transcribing", message: "Finishing recording…" });
      void send("native", { action: "stop" });
    }
  }
  function remoteControl(action: string, paste?: boolean) {
    const status = ref.current.status;
    // Annotator closes its comment panel with this; it never pastes (2026-10-12: the route was missing).
    if (action === "cancel") {
      if (!pending.current) return { code: 200, action: "unchanged", status };
      void cancel("api");
      return { code: 202, action: "cancel", status: ref.current.status };
    }
    const active =
      status === "recording" || status === "arming";
    if (action === "stop" || (action === "toggle" && active)) {
      stopRecording();
      return { code: 202, action: "stop", status: ref.current.status };
    }
    if (active) return { code: 200, action: "unchanged", status };
    if (!["idle", "ready", "loading"].includes(status))
      return { code: 409, error: "Operator is busy", status };
    void start(true, paste, false);
    return { code: 202, action: "start", status: ref.current.status };
  }
  async function run(audio: Audio, paste = false) {
    const current = ref.current;
    const chosen = models.find((m) => m.id === current.selected)!;
    if (current.loaded !== chosen.id) {
      waitingAudio.current = audio;
      patch({ status: "transcribing", message: "Preparing model for transcription…" });
      // A load that failed during the recording (which went on) is tried again now.
      if (!modelLoading.current) void load();
      return;
    }
    waitingAudio.current = null;
    const job = {
      id: pending.current?.id ?? crypto.randomUUID(),
      navigate: pending.current?.navigate,
      navigationContext: pending.current?.navigationContext,
      pauseTranscription: pending.current?.pauseTranscription,
      postProcessing: pending.current?.postProcessing,
      alternatives: pending.current?.alternatives,
      termFix: pending.current?.termFix,
      dictionary: pending.current?.dictionary,
      submit: pending.current?.submit,
      paste,
      language: pending.current?.language ?? current.language,
      audio,
      restarts: pending.current?.restarts,
      recordingAt: pending.current?.recordingAt,
      keptCancelled: pending.current?.keptCancelled,
      calibrate: pending.current?.calibrate,
      keepPrint: pending.current?.keepPrint,
    };
    pending.current = job;
    patch({
      status: "transcribing",
      error: "",
      message: `Transcribing with ${chosen.name}…`,
    });
    await send(chosen.engine, {
      action: "transcribe",
      model: chosen.id,
      // The recording is the in-memory session named by the request ID.
      samples: audio.samples ?? 0,
      language: job.language,
      requestId: job.id,
      context: audio.context || "",
      contextSource: audio.contextSource,
      pauseTranscription: job.pauseTranscription,
      ...(job.postProcessing ? { postProcessing: job.postProcessing } : {}),
      ...(job.postProcessing && job.alternatives ? { alternatives: true } : {}),
      ...(job.termFix ? { termFix: true } : {}),
      ...(job.calibrate && job.keepPrint ? { keepPrint: job.keepPrint } : {}),
      // Commands are also matched by sound against calibrated targets (no cost without calibrations).
      ...(job.navigate ? { matchPrints: true } : {}),
      ...(job.postProcessing && wantsLayout(job.navigationContext, current) ? { layout: true } : {}),
      ...decisionApp(job.navigationContext, current),
      // The language when Whisper is unsure at the stop (SpeechRoute.swift).
      ...(previousLanguage(current.runs) ? { previousLanguage: previousLanguage(current.runs) } : {}),
      // Where Silero last heard speech: lets the worker skip a silent tail after the last pause.
      ...(job.pauseTranscription && typeof audio.speechEnd === "number" ? { speechEnd: audio.speechEnd } : {}),
      dictionary: job.dictionary ?? (
        current.dictionaryEnabled && chosen.id.startsWith("whisper")
          ? wordsFor(current.dictionary, current.dictionaryApps)
          : []),
    });
  }
  /** Post-processing: the speech worker prefills this dictation's reference line (dictionary
   *  words, then screen terms once the context is ready) while the user is still talking. */
  function prepareCleanup(job: NonNullable<typeof pending.current>, context: string) {
    if (!job.postProcessing || job.navigate || !ref.current.loaded || ref.current.loaded !== ref.current.selected) return;
    void invoke("send", { engine: "speech", command: {
      action: "prepareCleanup", requestId: job.id, postProcessing: job.postProcessing, language: job.language,
      dictionary: job.dictionary ?? [], context,
    }}).catch(() => {});
  }
  /** The speech worker routes this recording: Whisper detects the language once it has heard
   *  enough speech, while recording goes on. */
  function prepareSpeech(job: NonNullable<typeof pending.current>) {
    void invoke("send", { engine: "speech", command: { action: "prepareSpeech", requestId: job.id, language: job.language } }).catch(() => {});
  }
  function cancelFromEscape() {
    // Native and local events may both arrive. Clearing pending in cancel()
    // makes the second event harmless, including before the native reply.
    if (!pending.current || (! ["arming", "recording"].includes(ref.current.status) && !(pending.current.navigate && ref.current.status === "transcribing"))) return;
    void cancel("escape");
  }
  /** Frees a recording's samples in operator-native, which tells the speech worker to free its copy. */
  function releaseAudio(requestId: string | undefined) {
    if (requestId) void send("native", { action: "releaseAudio", requestId });
  }
  /** `reason`: what cancelled, for helpers.log (operator-native notes it with the recording's end). */
  async function cancel(reason = "cancel") {
    if (pending.current) patch({ cancelledAt: Date.now() });
    // Escape is Operator's while it records, in every app: one press in a long dictation must not
    // throw minutes of speech away (recordings of 5–10 minutes vanished). A
    // dictation recording for KEEP_CANCELLED_SECONDS or more is transcribed into the history
    // instead, never pasted.
    const keep = pending.current;
    if (keep && !keep.navigate && ref.current.status === "recording" && keep.recordingAt &&
        Date.now() - keep.recordingAt >= KEEP_CANCELLED_SECONDS * 1000) {
      keep.paste = false;
      keep.submit = false;
      keep.keptCancelled = true;
      finishWaiters({ code: 409, error: "Dictation cancelled; the transcript goes to the history", pasted: false });
      stopRecording();
      patch({ message: "Cancelled: transcribing into the history, not pasting." });
      return;
    }
    if (pending.current?.pauseTranscription || pending.current?.postProcessing) void invoke("send", { engine: "speech", command: {action: "discardPauses", requestId: pending.current.id} }).catch(() => {});
    // During a recording operator-native's cancel frees it; afterwards this does.
    if (!["arming", "recording"].includes(ref.current.status)) releaseAudio(pending.current?.id);
    pauseInFlight.current = null;
    pauseWaiting.current = null;
    sequence.current?.cancel();
    if (activeCommand.current) { activeCommand.current.status = "cancelled"; activeCommand.current.message = "Command cancelled"; saveRun(activeCommand.current); activeCommand.current = null; }
    const commandOnly = !!(pending.current?.navigate && ref.current.status === "transcribing");
    if (pastePending.current) {
      void send("native", { action: "cancelPaste", requestId: pastePending.current });
      pastePending.current = null;
    }
    void send("native", {action:"cancelNavigationWindow"});
    finishWaiters({ code: 409, error: "Dictation cancelled", pasted: false });
    const current = ref.current;
    if (recordingSession.current) {
      recordingSession.current = false;
      void send("native", { action: "feedback", state: "cancelled" });
    }
    pending.current = null;
    waitingAudio.current = null;
    stopAfterArm.current = false;
    if (commandOnly) { patch({ status: ref.current.loaded ? "ready" : "idle", message: "Command cancelled" }); return; }
    if (current.status === "recording" || current.status === "arming") {
      await send("native", { action: "cancel", reason });
      patch({ status: ref.current.loaded ? "ready" : modelLoading.current ? "loading" : "idle" });
      return;
    }
    const engine = models.find((m) => m.id === current.selected)!.engine;
    modelLoading.current = false;
    patch({
      status: "idle",
      loaded: undefined,
      message: "Cancelled. Ready when you are.",
    });
    if (desktop) await invoke("restart", { engine }).catch(() => {});
  }
  useEffect(() => {
    if (!desktop) return;
    let disposed = false;
    let unlisten: (() => void) | undefined;
    let stopControl: (() => void) | undefined;
    void listen<{
      id: string;
      action: string;
      paste?: boolean;
      expires: number;
    }>("dictation-control", ({ payload }) => {
      if (disposed) return;
      if (payload.action === "stopAndWait" && Date.now() < payload.expires) {
        if (activeCommand.current || pending.current?.navigate) {
          void invoke("control_reply", { id: payload.id, result: { code: 409, error: "A voice command is executing; no dictation paste is pending", pasted: false } });
          return;
        }
        if (!["arming", "recording", "transcribing"].includes(ref.current.status)) {
          void invoke("control_reply", { id: payload.id, result: { code: 409, error: "No dictation is active", pasted: false } });
          return;
        }
        if (pending.current) { pending.current.paste = true; pending.current.navigate = false; }
        const timer = setTimeout(() => {
          completionWaiters.current.delete(payload.id);
          void invoke("control_reply", { id: payload.id, result: { code: 504, error: "Timed out waiting for transcription and paste", pasted: false } });
        }, 119000);
        completionWaiters.current.set(payload.id, timer);
        stopRecording();
        return;
      }
      const result =
        Date.now() >= payload.expires
          ? { code: 503, error: "Request expired before Operator could handle it" }
          : remoteControl(payload.action, payload.paste ?? undefined);
      void invoke("control_reply", { id: payload.id, result });
    }).then((stop) => {
      if (disposed) stop();
      else stopControl = stop;
    });
    void invoke<{ enabled: boolean; error: string | null; url?: string; port?: number; defaultPort?: number }>("control_status").then((api) => {
      setApiError(api.error); setApiEnabled(api.enabled);
      if (api.url) setApiUrl(api.url);
      if (api.port) setPortDraft(String(api.port));
      if (api.defaultPort) setDefaultPort(api.defaultPort);
    });
    listen<Event>("worker", async ({ payload: event }) => {
      const current = ref.current;
      // Optional work must never cancel capture when dispatch fails. One request
      // at a time; later pauses can include all audio not yet prepared.
      const sendPause = (job: NonNullable<typeof pending.current>, hint: Event) => {
        const loaded = ref.current.loaded;
        pauseInFlight.current = job.id;
        void invoke("send", {engine: "speech", command: {
          action: "preparePause", model: loaded, requestId: job.id,
          endSeconds: hint.endSeconds, cutSample: hint.cutSample, language: job.language,
          dictionary: job.dictionary ?? [], context: hint.context || "", contextSource: hint.contextSource,
          ...(job.postProcessing ? { postProcessing: job.postProcessing } : {}),
          ...(job.postProcessing && job.alternatives ? { alternatives: true } : {}),
          ...(job.termFix ? { termFix: true } : {}),
          ...decisionApp(job.navigationContext, current),
          ...(hint.sentenceCut ? { sentenceCut: true } : {}),
          ...(current.streamText ? { stream: true } : {}),
          ...(job.postProcessing && wantsLayout(job.navigationContext, current) ? { layout: true } : {}),
        }}).catch(() => { if (pending.current?.id === job.id) job.pauseFailed = true; })
          .finally(() => { if (pending.current?.id !== job.id && pauseInFlight.current === job.id) pauseInFlight.current = null; });
      };
      if (event.type === "audioPause") {
        const job = pending.current;
        if (!job?.pauseTranscription || job.pauseFailed || job.navigate || event.requestId !== job.id ||
            current.status !== "recording" || !current.loaded || current.loaded !== current.selected) return;
        if (pauseInFlight.current) {
          // The newest hint waits for the one in flight (live transcription refreshes the
          // open window at every hint); a sentence gap never replaces a waiting Silero pause.
          if (pauseInFlight.current === job.id && !(pauseWaiting.current && !pauseWaiting.current.sentenceCut && event.sentenceCut)) pauseWaiting.current = event;
          return;
        }
        sendPause(job, event);
        return;
      }
      if (event.type === "screenContextReady") {
        const job = pending.current;
        if (job && event.requestId === job.id && current.status === "recording") prepareCleanup(job, event.context || "");
        return;
      }
      if (event.type === "streamText") {
        const job = pending.current;
        if (job && event.requestId === job.id && ref.current.status === "recording" && event.text) {
          patch({ liveText: event.text });
        }
        return;
      }
      if (event.type === "pauseReady") {
        if (pauseInFlight.current === event.requestId) pauseInFlight.current = null;
        const job = pending.current;
        if (job && job.id === event.requestId) {
          if (event.message) job.pauseFailed = true;
          patch({pausePreparedSeconds: event.message ? 0 : event.preparedSeconds ?? 0});
        }
        {
          const waiting = pauseWaiting.current;
          pauseWaiting.current = null;
          if (waiting && job && job.id === waiting.requestId && !job.pauseFailed && !pauseInFlight.current &&
              ref.current.status === "recording" && ref.current.loaded === ref.current.selected) sendPause(job, waiting);
        }
        return;
      }
      if (event.type === "cleanupProgress" || event.type === "cleanupLoaded" || event.type === "cleanupError") {
        // Only the model the setting asks for; a late event from an earlier choice is ignored.
        if (event.model !== current.postProcessing) return;
        const state: CleanupState = event.type === "cleanupLoaded" ? { model: event.model, state: "ready" }
          : event.type === "cleanupError" ? { model: event.model, state: "error", message: event.message }
          : { model: event.model, state: typeof event.percent === "number" ? "downloading" : "loading", percent: event.percent, message: event.message };
        patch({ cleanupState: state });
        return;
      }
      // Helper diagnostics (stderr lines arrive as `log`) are not shown; they must not re-render.
      if (event.type === "cleanupUnloaded" || event.type === "log") return;
      if (event.type === "permissions") {
        patch({
          permissions: {
            ...current.permissions,
            microphone: !!event.microphone,
            screenCapture: !!event.screenCapture,
          },
        });
        return;
      }
      if (event.type === "online" && event.engine === "native") {
        void send("native", { action: "prepareMicrophone", microphone: ref.current.microphone });
      }
      if (event.type === "microphones") {
        patch({ microphones: event.devices ?? [], defaultMicrophone: event.defaultUid ?? "" });
        return;
      }
      if (event.type === "keyboardPermissions") {
        patch({
          permissions: {
            ...current.permissions,
            accessibility: !!event.accessibility,
            hotkey: !!event.hotkey,
              secureInput: !!event.secureInput,
          },
        });
        return;
      }
      if (event.type === "gesture") {
        if (event.gesture === "escape") {
          cancelFromEscape();
          return;
        }
        // Set when the event tap already started recording; start() adopts or cancels it.
        const hotkeyRequest = event.requestId;
        if (event.gesture === "holdCancel") {
          // Another key while holding the shortcut: drop the recording.
          if (["recording", "arming"].includes(current.status) && !pending.current?.navigate) void cancel("another key during the hold");
          return;
        }
        // `toggle`: a recorded key combination (Operator) starts and finishes alike.
        // Return finishes a dictation and sends it (Return after the paste).
        if (event.gesture === "submit") {
          if (!["recording", "arming"].includes(current.status) || !pending.current) return;
          if (!pending.current.navigate) pending.current.submit = true;
          stopRecording();
          return;
        }
        if (["recording", "arming"].includes(current.status) && ["single", "command", "holdEnd", "toggle"].includes(event.gesture || "")) {
          if (hotkeyRequest) void send("native", { action: "cancel", requestId: hotkeyRequest });
          stopRecording();
        } else if (event.gesture === "command") {
          if (current.voiceCommands) void start(true, undefined, true, hotkeyRequest);
          else patch({ message: "Enable Voice app commands in Settings to use this shortcut." });
        } else if (event.gesture === "double" || event.gesture === "holdStart" || event.gesture === "toggle")
          void start(true, undefined, false, hotkeyRequest);
        else if (
          event.gesture === "single" &&
          ["ready", "idle"].includes(current.status)
        ) {
          const parts = shortcutParts(current.shortcut);
          if (parts) patch({ message: `${parts.start} ${parts.key} to start.` });
        } else if (hotkeyRequest) void send("native", { action: "cancel", requestId: hotkeyRequest });
        return;
      }
      if (event.type === "recording") {
        if (!pending.current) { void send("native", { action: "cancel", reason: "no dictation waits for it" }); return; }
        if (event.requestId && event.requestId !== pending.current.id) return;
        pending.current.navigationContext = event.navigationContext;
        pending.current.recordingAt ??= Date.now();
        const appId = recordingPlace(event.navigationContext).appId;
        if (appId && current.dictionaryEnabled) pending.current.dictionary = wordsFor(current.dictionary, current.dictionaryApps, appId);
        prepareCleanup(pending.current, "");
        prepareSpeech(pending.current);
        patch({ status: "recording", message: "Listening. Take your time.", liveText: "", lastNavigationContext: event.navigationContext, lastInputDevice: event.inputDevice });
        if (stopAfterArm.current) {
          stopAfterArm.current = false;
          stopRecording();
        }
        return;
      }
      if (event.type === "audio" && typeof event.samples === "number") {
        if (!pending.current || (event.requestId && event.requestId !== pending.current.id)) {
          if (event.requestId) releaseAudio(event.requestId);
          return;
        }
        const paste = !!event.recorded && !!pending.current?.paste;
        void run(
          {
            samples: event.samples,
            context: event.context,
            contextSource: event.contextSource,
            speechEnd: event.speechEnd,
          },
          paste,
        );
        return;
      }
      if (event.type === "loaded" && event.model === current.selected) {
        modelLoading.current = false;
        const idle = ["idle", "ready", "loading"].includes(current.status);
        patch({
          loaded: event.model,
          downloadProgress: undefined,
          ...(idle ? { status: "ready" as const, message: "Model loaded. Ready when you are.", error: "" } : {}),
        });
        if (waitingAudio.current && pending.current) {
          void run(waitingAudio.current, pending.current.paste);
        }
        // Operator: Language detection changed while the model was loading.
        if (event.detector && event.detector !== ref.current.languageDetector) void load();
        return;
      }
      if (event.type === "serverTest") {
        if (event.requestId && event.requestId === current.serverTest?.requestId)
          patch({ serverTest: { requestId: event.requestId, result: { addresses: event.addresses ?? [], gpu: event.gpu, error: event.error } } });
        return;
      }
      if (event.type === "serverStatus") {
        patch({ serverStatus: { state: event.state ?? "off", name: event.name, address: event.address, latency: event.latency, error: event.error } });
        return;
      }
      if (event.type === "progress") {
        // Download progress carries a percentage; the status card's bar fills with it.
        const downloadProgress = typeof event.percent === "number" ? event.percent / 100 : undefined;
        if (!["arming", "recording"].includes(current.status))
          patch({ message: event.message || "Working…", downloadProgress });
        else patch({ downloadProgress });
        return;
      }
      if (event.type === "result") {
        const job = pending.current;
        if (!job || event.requestId !== job.id || job.resultHandled) return;
        job.resultHandled = true;
        releaseAudio(job.id);
        if (job.calibrate) {
          pending.current = null;
          if (recordingSession.current) { recordingSession.current = false; void send("native", { action: "feedback", state: "complete" }); }
          patch({ status: "ready", message: "Take heard." });
          endCalibration(event.text || "");
          return;
        }
        const result: Run = {
          id: job.id,
          mode: job.navigate ? "routine" : "dictation",
          model: event.model!,
          text: event.text || "",
          seconds: event.seconds || 0,
          duration: event.duration || 0,
          language: typeof event.language === "string" && event.language ? event.language : job.language,
          created: new Date().toISOString(),
          ...(runCleanup(event.cleanup) ? { cleanup: runCleanup(event.cleanup) } : {}),
          ...(event.termFix?.length ? { termFix: event.termFix.map(({ heard, term }) => ({ heard, term })) } : {}),
          ...(event.route ? { route: event.route } : {}),
          ...(event.server ? { server: event.server } : {}),
          ...recordingPlace(job.navigationContext),
          ...(job.paste ? {} : { delivery: "copied" as const }),
        };
        const runs = result.text.trim()
          ? storeRuns([result, ...current.runs.filter((run) => run.id !== result.id)])
          : current.runs;
        if (!job.navigate && result.text.trim() && current.server.enabled && current.server.account && current.server.platform) {
          void invoke("server_transcript", { platform: current.server.platform, transcript: {
            source_id: result.id, text: result.text, created_at: result.created,
            application: result.appName ?? null, application_id: result.appId ?? null,
            language: result.language, audio_seconds: result.duration, transcription_seconds: result.seconds,
          } }).catch(() => { /* Local history remains available when the platform cannot be reached. */ });
        }
        const counts = { ...current.cleanupCounts };
        const counters: Record<string, keyof CleanupCounts> = { cleaned: "cleaned", kept: "keptOriginal", timeout: "timedOut", unchanged: "unchanged" };
        const counter = event.cleanup ? counters[event.cleanup.status] : undefined;
        if (counter) counts[counter] += 1;
        const alternatives = alternativeCounts(event.cleanup);
        if (alternatives.offered) counts.alternativesOffered += 1;
        if (alternatives.applied) counts.alternativesApplied += 1;
        patch({
          ...(job.navigate ? {} : { lastScreenContext: event.screenContext, lastPauseTranscription: event.pauseTranscription }),
          lastRoute: event.route ?? undefined,
          ...(counter || alternatives.offered ? { cleanupCounts: counts } : {}),
          status: job.paste && result.text ? "transcribing" : "ready",
          runs,
          message: !result.text
            ? "No speech detected."
            : job.keptCancelled ? "Cancelled: the transcript is in the history, not pasted." : "Transcription complete.",
        });
        if (job.navigate && result.text.trim()) {
          const commandStarted = performance.now();
          const commandRun = newRun(job.id, result.text, { appId: typeof job.navigationContext?.appId === "string" ? job.navigationContext.appId : undefined, appName: typeof job.navigationContext?.appName === "string" ? job.navigationContext.appName : undefined, pointerDisplayId: typeof job.navigationContext?.pointerDisplayId === "string" ? job.navigationContext.pointerDisplayId : undefined });
          commandRun.decisions.push({ purpose: "speech_recognition", input: { mode: "routine" }, engine: event.model || "unknown", version: "1", milliseconds: Math.round((event.seconds ?? 0) * 1000), answer: { model: event.model, duration: event.duration } });
          activeCommand.current = commandRun;
          void send("native", { action: "feedback", state: "transcribing" });
          saveRun(commandRun);
          const recordCommand = (status: CommandRun["status"], message: string) => { commandRun.status = status; commandRun.message = message; commandRun.milliseconds = Math.round(performance.now() - commandStarted); saveRun(commandRun); if (!["running", "planning"].includes(status)) activeCommand.current = null; };
          patch({ status: "transcribing", message: "Checking voice command…" });
          const cancelled = () => pending.current?.id !== job.id || disposed;
          // Local rules only. Anything they cannot plan is dictation.
          try {
            const inventory = await commandInventory(result.text);
            if (cancelled()) return;
            // The online planner (off, see routines/skills.ts) would see only compound or control requests and saved command names.
            const planner: Planner | undefined = onlinePlanner && (isCompoundOrControl(result.text, controlTrial) || hasRoutineName(result.text))
              ? (text, context) => invoke("plan_routine", { text, context, controlTrial }) : undefined;
            const prepared = await prepareRoutine(commandRun, inventory, planner, cancelled);
            const routine = prepared.routine;
            let plan = prepared.plan;
            if (cancelled()) return;
            // No rule matched the words: the closest calibrated target by sound, when close enough.
            if (!plan && event.prints) {
              const byPrint = printPlan(event.prints, inventory);
              commandRun.decisions.push({ purpose: "audio_fingerprint", engine: "whisper encoder + dtw", version: "1", milliseconds: Math.round((event.prints.seconds ?? 0) * 1000),
                input: { heard: result.text }, answer: event.prints, reason: byPrint ? "Close enough to a calibrated target" : "No calibrated target close enough" });
              if (byPrint) { try { resolvePlan(byPrint, inventory, commandRun.context); plan = byPrint; } catch { /* the target is gone: dictation */ } }
            }
            if (plan) {
              commandRun.plan = plan;
              recordCommand("running", "Executing verified steps");
              const lastStep = `${job.id}:${plan.steps.length - 1}`;
              const execution = await sequence.current!.run(job.id, plan, inventory, commandRun.context, executeNative, record => {
                commandRun.steps = [...commandRun.steps.filter(s => s.id !== record.id), record]; saveRun(commandRun);
                // The last step has started: the waveform goes now, not when the app confirms it (Spaces
                // confirms a room switch about 0.5 s after the screen moved).
                if (record.id === lastStep && record.status === "running" && recordingSession.current) {
                  recordingSession.current = false;
                  void send("native", { action: "feedback", state: "complete" });
                }
              });
              completeRun(commandRun, execution);
              commandRun.milliseconds = Math.round(performance.now() - commandStarted); saveRun(commandRun);
              if (routine) { try { recordRoutineOutcome(routine.id, routine.version, commandRun); } catch { commandRun.message += " (Command statistics could not be saved)"; saveRun(commandRun); } }
              if (cancelled()) return;
              if (execution.attempted) {
                pending.current = null; activeCommand.current = null;
                if (recordingSession.current) { recordingSession.current = false; void send("native", { action: "feedback", state: "complete" }); }
                patch({ status: "ready", message: execution.message, lastNavigation: `${execution.status}: ${execution.message}` });
                finishWaiters({ code: 409, error: execution.message, pasted: false });
                return;
              }
              recordCommand("rejected", execution.message);
            } else recordCommand("dictation", "No command matched; handled as dictation");
          } catch (error) { if (cancelled()) return; recordCommand("failed", `${error instanceof Error ? error.message : String(error)}; no actions performed`); }
          patch({ status: job.paste ? "transcribing" : "ready", lastNavigation: `${commandRun.status}: ${commandRun.message}` });
        }
        // Keep command fallback cancellable until native paste acknowledges dispatch.
        const commandPaste = !!(job.navigate && job.paste && result.text);
        if (!commandPaste) pending.current = null;
        else activeCommand.current = readHistory().find(run => run.id === job.id) || null;
        if (recordingSession.current && !commandPaste) {
          recordingSession.current = false;
          void send("native", { action: "feedback", state: "complete" });
        }
        if (job.paste && result.text) {
          pastePending.current = job.id;
          void send("native", { action: "paste", text: result.text, requestId: job.id, ...(job.submit ? { submit: true } : {}) }).then(ok => {
            if (!ok) { pastePending.current = null; finishWaiters({ code: 500, error: "Could not send paste", pasted: false }); }
          });
        } else {
          finishWaiters({ code: 422, error: result.text ? "Paste was not requested" : "No speech detected", pasted: false });
        }
        return;
      }
      if (event.type === "error") {
        if (event.requestId && event.requestId !== pending.current?.id && event.requestId !== pastePending.current) return;
        if (event.engine === "speech") modelLoading.current = false;
        // A speech worker error that names no recording (a failed load) does not end the one in
        // progress: operator-native keeps its audio, and the stop loads the model again (run).
        if (event.engine === "speech" && !event.requestId && pending.current && ["arming", "recording"].includes(current.status)) {
          patch({ error: event.message || "The speech engine returned an error." });
          return;
        }
        if (["arming", "recording"].includes(current.status))
          void send("native", { action: "cancel", reason: `error: ${event.message ?? ""}`.slice(0, 200) });
        pastePending.current = null;
        finishWaiters({ code: 500, error: event.message || "Dictation failed", pasted: false });
        if (recordingSession.current) {
          recordingSession.current = false;
          void send("native", { action: "feedback", state: "error" });
        }
        waitingAudio.current = null;
        if (pending.current && !["arming", "recording"].includes(current.status)) releaseAudio(pending.current.id);
        pending.current = null;
        patch({
          downloadProgress: undefined,
          status: current.loaded === current.selected ? "ready" : modelLoading.current ? "loading" : "idle",
          error: event.message || (event.engine === "speech" ? "The speech engine returned an error." : "The engine returned an error."),
        });
        return;
      }
      if (event.type === "cancelled") {
        if (event.requestId && event.requestId !== pending.current?.id) return;
        finishWaiters({ code: 409, error: "Dictation cancelled", pasted: false });
        pending.current = null;
        patch({
          status: current.loaded === current.selected ? "ready" : modelLoading.current ? "loading" : "idle",
          message: "Ready when you are.",
        });
        return;
      }
      if (event.type === "copied") patch({ message: "Copied to clipboard." });
      if (["pasted", "pasteSkipped"].includes(event.type) && event.requestId === pastePending.current) {
        pastePending.current = null;
        if (pending.current?.id === event.requestId && pending.current.navigate) {
          pending.current = null;
          activeCommand.current = null;
          recordingSession.current = false;
          void send("native", { action: "feedback", state: "complete" });
        }
        const delivered = event.type === "pasted" ? "pasted" as const : "not_pasted" as const;
        const runs = current.runs.some(run => run.id === event.requestId) ? storeRuns(current.runs.map(run => run.id === event.requestId ? { ...run, delivery: delivered } : run)) : current.runs;
        patch({ status: "ready", runs, message: event.type === "pasted" ? "Paste shortcut sent to your active app." : event.message || "Paste skipped." });
        finishWaiters(event.type === "pasted"
          ? { code: 200, status: "complete", transcribed: true, pasted: true }
          : { code: 409, error: event.message || "Paste skipped", transcribed: true, pasted: false });
      }
      // ⌘V reached the app but its focused text did not change (native PasteCheck),
      // so the transcript stayed on the clipboard.
      if (event.type === "pasteFailed" && event.requestId) {
        const runs = storeRuns(current.runs.map(run => run.id === event.requestId ? { ...run, delivery: "not_pasted" as const } : run));
        patch({ runs, ...(current.status === "ready" ? { message: event.message || "Not pasted. Transcript copied to your clipboard." } : {}) });
      }
      const speechJob = pending.current;
      if (event.type === "exited" && event.engine === "speech" && speechJob && !speechJob.resultHandled && (speechJob.restarts ?? 0) < MAX_SPEECH_RESTARTS &&
          ["arming", "recording", "transcribing"].includes(current.status)) {
        // operator-native still holds the recording: restart the worker (Rust has operator-native replay
        // the audio to it) and send the transcription again once the model is loaded.
        speechJob.restarts = (speechJob.restarts ?? 0) + 1;
        modelLoading.current = false;
        pauseInFlight.current = null;
        pauseWaiting.current = null;
        if (current.status === "transcribing" && speechJob.audio && !waitingAudio.current) waitingAudio.current = speechJob.audio;
        patch({ cleanupState: undefined });
        void load();
        return;
      }
      if (event.type === "exited" && event.engine === "speech") {
        // Too many stops during the same recording, or one with nothing in flight.
        const lost = !!pending.current && ["arming", "recording", "transcribing"].includes(current.status);
        modelLoading.current = false;
        if (pending.current && !["arming", "recording"].includes(current.status)) releaseAudio(pending.current.id);
        pending.current = null;
        if (["arming", "recording"].includes(current.status))
          void send("native", { action: "cancel", reason: "the speech engine kept stopping" });
        finishWaiters({ code: 500, error: "Speech worker stopped", pasted: false });
        waitingAudio.current = null;
        if (recordingSession.current) {
          recordingSession.current = false;
          void send("native", { action: "feedback", state: "error" });
        }
        // The supervisor restarts it (src-tauri/src/supervisor.rs); `restarted` reloads the model.
        const restarting = event.restarting !== false;
        patch({
          status: restarting ? "loading" : "idle",
          loaded: undefined,
          downloadProgress: undefined,
          cleanupState: undefined,
          message: restarting ? "Restarting the speech engine…" : current.message,
          error: lost ? "The speech engine kept stopping during this recording, so the recording was lost." : "",
        });
        return;
      }
      if (event.type === "exited" && event.engine === "native") {
        // A recording operator-native had not handed over yet is gone. A transcription already sent finishes.
        const job = pending.current;
        if (job && !job.audio && !waitingAudio.current && !job.resultHandled && ["arming", "recording", "transcribing"].includes(current.status)) {
          if (job.pauseTranscription || job.postProcessing) void invoke("send", { engine: "speech", command: { action: "discardPauses", requestId: job.id } }).catch(() => {});
          pending.current = null;
          waitingAudio.current = null;
          stopAfterArm.current = false;
          recordingSession.current = false;
          finishWaiters({ code: 500, error: "The audio helper stopped; the recording was lost", pasted: false });
          patch({ status: current.loaded === current.selected ? "ready" : modelLoading.current ? "loading" : "idle", error: "The audio helper stopped, so this recording was lost. It restarts by itself." });
        }
        // A paste the helper was preparing never completes.
        if (pastePending.current) {
          if (pending.current?.id === pastePending.current) { pending.current = null; activeCommand.current = null; }
          pastePending.current = null;
          recordingSession.current = false;
          finishWaiters({ code: 500, error: "The audio helper stopped before pasting", pasted: false });
          patch({ status: current.loaded === current.selected ? "ready" : "idle", message: "Not pasted. Copy the transcript from the list." });
        }
        return;
      }
      if (event.type === "restarted") {
        patch(ref.current.workerFailed?.engine === event.engine ? { workerFailed: undefined, error: "" } : {});
        if (event.engine === "speech" && ref.current.loaded !== ref.current.selected && !modelLoading.current) void load();
        return;
      }
      if (event.type === "workerFailed") {
        patch({ workerFailed: { engine: event.engine, message: event.message || "A helper keeps stopping." }, error: event.message || "A helper keeps stopping.", status: ref.current.status === "loading" ? "idle" : ref.current.status });
        return;
      }
    }).then((stop) => {
      if (disposed) stop();
      else {
        unlisten = stop;
        void send("native", { action: "ping" });
        void load();
        void invoke<Event>("keyboard_status").then((event) =>
          patch({
            permissions: {
              ...ref.current.permissions,
              accessibility: !!event.accessibility,
              hotkey: !!event.hotkey,
              secureInput: !!event.secureInput,
            },
          }),
        );
      }
    });
    const onFocus = () => {
      void send("native", { action: "checkPermissions" });
      void send("native", { action: "microphones" });
      void invoke<Event>("keyboard_status").then((event) =>
        patch({
          permissions: {
            ...ref.current.permissions,
            accessibility: !!event.accessibility,
            hotkey: !!event.hotkey,
              secureInput: !!event.secureInput,
          },
        }),
      );
    };
    // Secure Input prevents the global event tap seeing Escape, but the
    // focused webview can still handle its own ordinary key events.
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !event.repeat) cancelFromEscape();
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("focus", onFocus);
    return () => {
      disposed = true;
      sequence.current?.cancel();
      unlisten?.();
      stopControl?.();
      window.removeEventListener("focus", onFocus);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, []);
  useEffect(() => {
    if (desktop)
      void invoke("publish_status", {
        snapshot: {
          status: view.status,
          commandActive: !!activeCommand.current || !!(pending.current?.navigate && view.status === "transcribing"),
          cancelledAt: view.cancelledAt ?? null,
          model: view.selected,
          loaded: view.loaded ?? null,
          queued: !!waitingAudio.current,
          autoPaste: view.autoPaste,
          pauseTranscription: view.pauseTranscription,
          pausePreparedSeconds: view.pausePreparedSeconds,
          lastPauseTranscription: view.lastPauseTranscription ?? null,
          microphone: view.permissions.microphone,
          lastScreenContext: view.lastScreenContext ? { tokens: view.lastScreenContext.tokens, promptTokens: view.lastScreenContext.promptTokens, reason: view.lastScreenContext.reason, source: view.lastScreenContext.source } : null,
          // Counts only, never text.
          postProcessing: postProcessingStatus(view.postProcessing, view.cleanupState, view.cleanupCounts),
          termFix: view.termFix, languageDetector: view.languageDetector, language: view.language, lastRoute: view.lastRoute ?? null,
          server: view.server.enabled ? { state: view.serverStatus?.state ?? "connecting", name: view.serverStatus?.name ?? null, latency: view.serverStatus?.latency ?? null, error: view.serverStatus?.error ?? null } : null,
          error: view.error || null,
        },
      });
  }, [
    view.cancelledAt,
    view.postProcessing,
    view.termFix,
    view.lastRoute,
    view.server,
    view.serverStatus,
    view.languageDetector,
    view.language,
    view.cleanupState,
    view.cleanupCounts,
    view.status,
    view.selected,
    view.loaded,
    view.autoPaste,
    view.pauseTranscription,
    view.pausePreparedSeconds,
    view.lastPauseTranscription,
    view.permissions.microphone,
    view.error,
    view.message,
    view.lastScreenContext,
  ]);
  useEffect(() => {
    if (desktop && view.screenContext) void send("native", { action: "prepareScreenContext" });
  }, [view.screenContext]);
  useEffect(() => {
    if (desktop) void invoke("set_shortcut", { shortcut: view.shortcut }).catch(() => {});
  }, [view.shortcut]);
  // What the event tap needs to start a hotkey recording without this webview.
  useEffect(() => {
    if (desktop)
      void invoke("set_activation", {
        snapshot: {
          armable: ["idle", "ready", "loading"].includes(view.status),
          voiceCommands: view.voiceCommands,
          sounds: view.recordingSounds,
          microphone: view.microphone,
          screenContext: view.screenContext,
          pauseTranscription: view.pauseTranscription,
        },
      }).catch(() => {});
  }, [view.status, view.voiceCommands, view.recordingSounds, view.microphone, view.screenContext, view.pauseTranscription]);
  useEffect(() => {
    if (desktop) void send("native", { action: "prepareMicrophone", microphone: view.microphone });
  }, [view.microphone]);
  const [loginItem, setLoginItem] = useState<string>("disabled");
  const [loginItemError, setLoginItemError] = useState<string | null>(null);
  useEffect(() => {
    if (!desktop || !details) return;
    void send("native", { action: "microphones" });
    void invoke<string>("login_item_status").then(setLoginItem).catch(error => setLoginItemError(String(error)));
  }, [details]);
  async function toggleLoginItem(enabled: boolean) {
    setLoginItemError(null);
    try { setLoginItem(await invoke<string>("set_login_item", { enabled })); }
    catch (error) { setLoginItemError(String(error)); }
  }
  const active = ["recording", "arming"].includes(view.status);
  function preference(key: "recordingSounds" | "dictionaryEnabled" | "screenContext" | "voiceCommands" | "streamText" | "rewrite", value: boolean) {
    localStorage.setItem(`operator.${key}`, JSON.stringify(value)); patch({ [key]: value });
  }
  useEffect(() => {
    if (!desktop) return;
    // Qwen3.5 4B needs about 4 GB: not on Macs with less than 16 GB, where it would slow everything.
    void invoke<{ memoryBytes?: number }>("system_info").then(info => {
      patch({ memoryBytes: info.memoryBytes });
      if (!smallMemory(info.memoryBytes) || ref.current.postProcessing === "none") return;
      patch({ postProcessing: "none", cleanupState: undefined });
      if (modelLoading.current || ref.current.loaded) void loadCleanup("none");
    }).catch(() => {});
  }, []);
  function saveDictionary(text: string, apps: DictionaryApps) {
    localStorage.setItem("operator.dictionary", JSON.stringify(text));
    localStorage.setItem("operator.dictionaryApps", JSON.stringify(apps));
    patch({ dictionary: text, dictionaryApps: apps });
  }
  const dictionarySyncing = useRef(false);
  const dictionarySyncAgain = useRef(false);
  async function runDictionarySync() {
    if (!desktop) return;
    if (dictionarySyncing.current) { dictionarySyncAgain.current = true; return; }
    const current = ref.current;
    if (!current.server.token.trim() || !current.server.addresses.trim()) return;
    dictionarySyncing.current = true;
    try {
      const text = current.dictionary;
      const apps = current.dictionaryApps;
      let state = track(text, apps, readSync(read("operator.dictionarySync", null)));
      localStorage.setItem("operator.dictionarySync", JSON.stringify(state));
      const call = (method: string, extra: Record<string, unknown> = {}) => invoke<{ status: number; body: { words?: RemoteWord[]; now?: number; error?: { message?: string } } }>("server_dictionary", {
        addresses: current.server.addresses, token: current.server.token, method, ...extra,
      });
      for (const id of [...state.pendingDeletes]) {
        const answer = await call("DELETE", { id });
        if (answer.status !== 200 && answer.status !== 404) throw new Error(answer.body?.error?.message || "The dictionary could not sync.");
        state = noteDeleted(state, id);
        localStorage.setItem("operator.dictionarySync", JSON.stringify(state));
      }
      for (const item of pendingPutWords(text, state)) {
        const answer = await call("PUT", { id: item.id, word: item.word });
        if (answer.status === 200) state = notePut(state, item.id);
        else if (answer.status !== 409) throw new Error(answer.body?.error?.message || "The dictionary could not sync.");
        localStorage.setItem("operator.dictionarySync", JSON.stringify(state));
      }
      const page = await call("GET", state.since == null ? {} : { since: state.since });
      if (page.status !== 200 || !Array.isArray(page.body?.words) || typeof page.body?.now !== "number") throw new Error(page.body?.error?.message || "The dictionary could not sync.");
      const latest = ref.current;
      if (latest.dictionary !== text || JSON.stringify(latest.dictionaryApps) !== JSON.stringify(apps)) {
        dictionarySyncAgain.current = true;
      } else {
        const applied = applyRemote(text, apps, state, page.body.words, page.body.now);
        localStorage.setItem("operator.dictionarySync", JSON.stringify(applied.state));
        if (applied.text !== text || JSON.stringify(applied.apps) !== JSON.stringify(apps)) saveDictionary(applied.text, applied.apps);
      }
    } catch (error) {
      setDictionaryNote(error instanceof Error ? error.message : "The dictionary could not sync.");
    } finally {
      dictionarySyncing.current = false;
      if (dictionarySyncAgain.current) { dictionarySyncAgain.current = false; void runDictionarySync(); }
    }
  }
  useEffect(() => {
    const handle = window.setTimeout(() => { void runDictionarySync(); }, 400);
    return () => window.clearTimeout(handle);
  }, [view.dictionary, view.dictionaryApps, view.server.token, view.server.addresses]);
  /** Dictionary → Export: a JSON file in Downloads, shown in Finder (Rust `export_dictionary`). */
  async function exportDictionary() {
    const current = ref.current;
    try {
      const path = await invoke<string>("export_dictionary", { contents: dictionaryFile(current.dictionary, current.dictionaryApps, productName) });
      setDictionaryNote(`Saved ${dictionaryTerms(current.dictionary).length} words to ${path.split("/").slice(-2).join("/")}.`);
    } catch (error) {
      setDictionaryNote(String(error));
    }
  }
  /** Dictionary → Import: merges a file made by Export (either product); never removes words. */
  async function importDictionary(file: File) {
    const current = ref.current;
    const result = mergeDictionary(current.dictionary, current.dictionaryApps, await file.text());
    if ("error" in result) { setDictionaryNote(result.error); return; }
    if (result.added || result.text !== current.dictionary || JSON.stringify(result.apps) !== JSON.stringify(current.dictionaryApps)) saveDictionary(result.text, result.apps);
    setDictionaryNote(mergeSummary(result));
  }
  /** Settings → Local API → Port: moves the API at once (Rust binds the new port first). */
  async function choosePort() {
    const port = Number(portDraft || defaultPort);
    if (String(port) === apiUrl.split(":").pop()) { setPortDraft(String(port)); setPortError(""); return; }
    try {
      const api = await invoke<{ url: string; port: number }>("set_control_port", { port });
      if (api.url) setApiUrl(api.url);
      setPortDraft(String(api.port ?? port)); setPortError("");
    } catch (error) {
      setPortError(String(error)); setPortDraft(apiUrl.split(":").pop()!);
    }
  }
  /** Settings → Operator server: stored, and sent to the worker at once (it reconnects
   *  when the address or token changed). */
  const [serverDraft, setServerDraft] = useState(() => ({ addresses: view.server.addresses, token: view.server.token, platform: view.server.platform || guessPlatform(view.server.addresses) }));
  function saveServer(next: ServerSettings) {
    localStorage.setItem("operator.server", JSON.stringify(storedServer(next)));
    // A test of another address or token no longer applies.
    const changed = next.addresses !== ref.current.server.addresses || next.token !== ref.current.server.token || !next.enabled;
    patch({ server: next, ...(serverReady(next) ? {} : { serverStatus: undefined }), ...(changed ? { serverTest: undefined } : {}) });
    void send("speech", { action: "server", server: serverCommand(next) });
  }
  /** Signed in: the device token comes from the Keychain, after the first load (the worker reconnects). */
  useEffect(() => {
    if (!desktop || !ref.current.server.account) return;
    invoke<string | null>("server_token").then(token => {
      if (token && token !== ref.current.server.token) saveServer({ ...ref.current.server, token });
    }).catch(() => {});
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  /** Sign in (server/docs/platform.md "Device"): the platform's page opens in the browser with a code;
   *  this polls until the user approved or denied it there. */
  const [signIn, setSignIn] = useState<{ code: string; error?: string } | null>(null);
  const signInRun = useRef(0);
  async function startSignIn() {
    const platform = serverDraft.platform.trim();
    const run = ++signInRun.current;
    setSignIn({ code: "" });
    try {
      const started = await invoke<{ deviceCode: string; userCode: string; interval?: number; expiresIn?: number }>("server_sign_in_start", { platform });
      setSignIn({ code: started.userCode });
      const until = Date.now() + (started.expiresIn ?? 600) * 1000;
      while (signInRun.current === run && Date.now() < until) {
        await new Promise(resolve => setTimeout(resolve, Math.max(1, started.interval ?? 2) * 1000));
        if (signInRun.current !== run) return;
        const poll = await invoke<{ status: string; token?: string; user?: string; team?: string; device?: string; addresses?: string[] }>("server_sign_in_poll", { platform, deviceCode: started.deviceCode });
        if (poll.status === "pending") continue;
        if (poll.status === "approved" && poll.token) {
          const addresses = ref.current.server.addresses.trim() || (poll.addresses ?? []).join(", ");
          saveServer({ ...ref.current.server, enabled: true, platform, token: poll.token, addresses, account: { user: poll.user ?? "", team: poll.team ?? "", device: poll.device ?? "" } });
          setServerDraft(draft => ({ ...draft, addresses, token: "" }));
          setSignIn(null);
          return;
        }
        setSignIn({ code: "", error: poll.status === "denied" ? "The sign-in was denied." : "The code expired. Sign in again." });
        return;
      }
      if (signInRun.current === run) setSignIn({ code: "", error: "The code expired. Sign in again." });
    } catch (error) {
      if (signInRun.current === run) setSignIn({ code: "", error: String(error) });
    }
  }
  function cancelSignIn() { signInRun.current++; setSignIn(null); }
  async function signOut() {
    try { await invoke("server_sign_out", { platform: ref.current.server.platform }); } catch { /* the Keychain entry goes anyway */ }
    saveServer({ ...ref.current.server, token: "", account: undefined });
  }
  function commitServerDraft() {
    // A signed-in device's token comes from the Keychain, never from the draft: an address change keeps it.
    const token = ref.current.server.account ? ref.current.server.token : serverDraft.token.trim();
    const next = { ...ref.current.server, addresses: serverDraft.addresses.trim(), token };
    if (next.addresses !== ref.current.server.addresses || next.token !== ref.current.server.token) saveServer(next);
  }
  /** Settings → Operator server → Test connection (whisper/…/Server/ServerTest.swift): the worker tests
   *  the saved addresses and token beside the dictation's connection and answers `serverTest`. */
  function testServer() {
    commitServerDraft();
    const requestId = `server-test-${Date.now()}`;
    patch({ serverTest: { requestId } });
    void send("speech", { action: "serverTest", requestId });
    setTimeout(() => {
      const test = ref.current.serverTest;
      if (test?.requestId === requestId && !test.result) patch({ serverTest: { requestId, result: { addresses: [], error: "the speech worker did not answer" } } });
    }, 20_000);
  }
  async function toggleApi(enabled: boolean) {
    setApiSaving(true); setApiError(null);
    try { await invoke("set_control_enabled", { enabled }); setApiEnabled(enabled); }
    catch (error) { setApiError(String(error)); }
    finally { setApiSaving(false); }
  }
  const chosenMicrophone = view.microphones.find(device => device.uid === view.microphone);
  const defaultMicrophone = view.microphones.find(device => device.uid === view.defaultMicrophone);
  const microphoneHint = view.lastInputDevice?.fellBack
    ? `Your chosen microphone was unavailable, so the last recording used ${view.lastInputDevice.name}.`
    : (view.microphone ? chosenMicrophone ?? defaultMicrophone : defaultMicrophone)?.bluetooth
      ? "Bluetooth microphones switch headphones to a lower-quality mode and can respond slowly."
      : view.microphone && !chosenMicrophone ? `Not connected. ${productName} uses the system default until it returns.`
      : undefined;
  async function retryWorker() {
    const failed = ref.current.workerFailed;
    if (!failed) return;
    patch({ workerFailed: undefined, error: "" });
    try { await invoke("retry_worker", { engine: failed.engine }); }
    catch (error) { patch({ workerFailed: failed, error: String(error) }); }
  }
  function chooseShortcut(shortcut: Shortcut) {
    localStorage.setItem("operator.shortcut", JSON.stringify(shortcut));
    patch({ shortcut });
  }
  const recorder = useShortcutRecorder(view.shortcut, chooseShortcut);
  const recorded = parseShortcut(view.shortcut);
  function chooseMicrophone(uid: string) {
    const name = view.microphones.find(device => device.uid === uid)?.name ?? "";
    localStorage.setItem("operator.microphone", JSON.stringify(uid));
    localStorage.setItem("operator.microphoneName", JSON.stringify(name));
    patch({ microphone: uid, microphoneName: name, lastInputDevice: undefined });
  }
  const dictationRuns = useMemo(() => view.runs.filter(run => run.mode !== "routine" && !routineRunIds.has(run.id)), [view.runs, routineRunIds]);
  // Stable between renders, so the memoized TranscriptList skips the renders of every worker event.
  const noTranscriptionsYet = useMemo(() => noTranscriptions(view.shortcut), [view.shortcut]);
  const commandContext = {appId:typeof view.lastNavigationContext?.appId === "string" ? view.lastNavigationContext.appId : undefined, appName:typeof view.lastNavigationContext?.appName === "string" ? view.lastNavigationContext.appName : undefined};
  const commandMode = !!pending.current?.navigate;
  const contextStatus = !view.lastScreenContext ? "Nothing captured yet this session." : view.lastScreenContext.tokens > 0 ? `Last dictation used ${view.lastScreenContext.tokens} words of screen context (${view.lastScreenContext.promptTokens} prompt tokens).` : view.lastScreenContext.reason === "budget_full" ? "Last dictation: screen text did not fit next to your dictionary." : view.lastScreenContext.reason === "filtered" ? "Last dictation: the screen had no distinctive words." : view.lastScreenContext.reason === "silent_audio" ? "Last recording had no speech." : "Last dictation used no screen context.";
  // send() only reads refs, so the first render's copy stays valid and TranscriptList can skip renders.
  const copyText = useCallback((text: string) => void send("native", {action:"copy", text}), []);
  const commandsOn = view.voiceCommands;
  const shown: Section = (!commandsOn && ["commands", "saved", "triggers"].includes(section)) || (section === "setup" && !setup) ? "transcriptions" : section;
  const today = useMemo(() => {
    const runs = dictationRuns.filter(run => dayLabel(run.created) === "Today");
    return { count: runs.length, words: runs.reduce((sum, run) => sum + words(run.text), 0) };
  }, [dictationRuns]);
  const termCount = useMemo(() => dictionaryTerms(view.dictionary).length, [view.dictionary]);
  const nav: [Section, string, typeof AudioLines, number?][][] = [
    [...(setup ? [["setup", "Set up", ListChecks]] as [Section, string, typeof AudioLines, number?][] : []), ["transcriptions", "Transcriptions", AudioLines], ...(commandsOn ? [["commands", "Commands", Command], ["saved", "Saved commands", Bookmark, savedCounts.routines || undefined]] as [Section, string, typeof AudioLines, number?][] : [])],
    [["dictionary", "Dictionary", BookOpenText, view.dictionaryEnabled ? termCount || undefined : undefined], ...(commandsOn ? [["triggers", "Triggers", Zap, savedCounts.triggers || undefined]] as [Section, string, typeof AudioLines, number?][] : [])],
  ];
  const titles = { setup: `Welcome to ${productName}`, transcriptions: "Transcriptions", dictionary: "Dictionary", settings: "Settings", commands: "Commands", saved: "Saved commands", triggers: "Triggers" } as Record<Section, string>;
  const parts = shortcutParts(view.shortcut);
  const shortcutHint = parts ? <>{parts.start} <kbd>{parts.key}</kbd></> : commandsOn ? <>Press <kbd>right ⌥</kbd> + <kbd>right ⌘</kbd></> : <>No dictation shortcut</>;
  // Return while recording finishes and presses Return after the paste.
  const sends = " Return finishes and sends.";
  const shortcutDetail = recorder?.recording ? "Press a modifier key such as left ⌥, or a combination such as ⌃⌥Space. Escape stops."
    : recorder?.error ? recorder.error
    : recorded?.modifier === "fn" ? "If fn also opens emoji or dictation, set System Settings → Keyboard → Press 🌐 key to Do Nothing."
    : recorded?.mode === "hold" ? `Hold to speak, release to finish.${sends}${recorded.modifier ? " Another key while holding cancels." : ""}`
    : recorded?.mode === "press" ? `Press to start, press again to finish.${sends} Escape cancels.`
    : !recorded ? `Record a modifier key to double-tap or hold, or a key combination. Right ⌥ + right ⌘ stays the command chord.`
    : `A single tap finishes.${sends} Escape cancels.`;
  const statusTitle = view.status === "recording" ? (commandMode ? "Listening for a command" : "Listening") : view.status === "arming" ? "Opening microphone" : view.status === "loading" ? "Getting ready" : view.status === "transcribing" ? (commandMode ? "Working on it" : "Writing") : "Ready";
  return <div className="window">
    <aside className="sidebar">
      <div className="titlebar-space" data-tauri-drag-region/>
      <div className={`status-card ${busy ? "busy" : ""}`}>
        <div className="status-text" aria-live="polite">
          <div className="status-row"><span className="status-title" key={statusTitle}>{statusTitle}</span>
            {view.status === "loading" ? <Progress label="Getting ready" value={view.downloadProgress}/> : <VoiceBars phase={view.status === "recording" ? "recording" : ["arming", "transcribing"].includes(view.status) ? "processing" : "idle"}/>}</div>
          <span className="status-hint">{view.status === "loading" ? view.message : busy ? <><kbd>esc</kbd> to cancel</> : shortcutHint}</span>
          {view.status === "recording" && view.liveText && <span className="status-live">{view.liveText}</span>}
        </div>
        {busy && <button className="cancel" aria-label="Cancel" onClick={() => void cancel()}>Cancel</button>}
        {!view.permissions.microphone && <button className="primary" onClick={() => void send("native", {action: "permissions"})}>Allow microphone</button>}
        {!view.permissions.hotkey && <button className="primary" onClick={() => void invoke("request_keyboard_permissions")}>Allow keyboard</button>}
      </div>
      <nav className="nav" aria-label="Sections">
        {nav.map((group, index) => <div className="nav-group" key={index}>{group.map(([key, label, Icon, count]) => <button key={key} className="nav-item plain" aria-label={label} aria-current={shown === key ? "page" : undefined} onClick={() => { setSection(key); setScrolled(false); setDictionaryNote(""); }}><Icon size={15} strokeWidth={1.9}/><span>{label}</span>{count !== undefined && <span className="count">{count}</span>}</button>)}</div>)}
      </nav>
      <div className="nav-footer"><button className="nav-item plain" aria-label="Settings" aria-current={shown === "settings" ? "page" : undefined} title="Settings (⌘,)" onClick={() => setSection("settings")}><Settings2 size={15} strokeWidth={1.9}/><span>Settings</span></button></div>
    </aside>
    <main className="content">
      <header className={`content-header ${scrolled ? "scrolled" : ""}`} data-tauri-drag-region>
        <div className="content-title" data-tauri-drag-region><h1 data-tauri-drag-region>{titles[shown]}</h1>
          {shown === "transcriptions" && today.count > 0 && <p data-tauri-drag-region>Today · {today.count} transcription{today.count === 1 ? "" : "s"} · {today.words.toLocaleString()} words</p>}
          {shown === "commands" && commandMode && <p data-tauri-drag-region>{view.message}</p>}
        </div>
        <div className="header-actions">
          {shown === "transcriptions" && dictationRuns.length > 0 && <label className="search"><Search size={13} aria-hidden="true"/><input ref={search} aria-label="Search transcriptions" placeholder="Search" value={query} onChange={e => setQuery(e.target.value)} onKeyDown={e => { if (e.key === "Escape" && query) { e.stopPropagation(); setQuery(""); } }}/></label>}
          {shown === "commands" && routineRunIds.size > 0 && <button onClick={() => writeHistory([])}>Clear history</button>}
          {shown === "dictionary" && <>
            <button aria-label="Import dictionary" title="Add the words from a dictionary file" disabled={busy} onClick={() => dictionaryPicker.current?.click()}>Import</button>
            <input ref={dictionaryPicker} aria-label="Dictionary file" type="file" accept=".json,application/json" hidden onChange={e => { const file = e.target.files?.[0]; e.target.value = ""; if (file) void importDictionary(file); }}/>
            <button aria-label="Export dictionary" title="Save the dictionary to Downloads" disabled={!termCount} onClick={() => void exportDictionary()}>Export</button>
          </>}
        </div>
      </header>
      <div className="content-body scroll" key={shown} onScroll={e => setScrolled(e.currentTarget.scrollTop > 2)}><SectionBoundary>
        {(view.error || apiError) && <p className="notice" role="alert">{view.error || apiError}{view.workerFailed && <> <button aria-label="Retry" onClick={() => void retryWorker()}>Retry</button></>}</p>}
        {shown === "setup" && <Onboarding permissions={view.permissions} shortcut={view.shortcut} runs={dictationRuns} since={setupSince}
          model={{ loaded: view.loaded === view.selected, loading: modelLoading.current || view.status === "loading", progress: view.downloadProgress, message: view.message, error: view.loaded !== view.selected ? view.error || undefined : undefined }}
          allowMicrophone={() => void send("native", { action: "permissions" })} allowKeyboard={() => void invoke("request_keyboard_permissions")}
          retryModel={() => { patch({ error: "" }); void load(); }} finish={finishSetup}
          cleanup={{ setting: view.postProcessing, state: view.cleanupState }} retryCleanup={() => void loadCleanup(view.postProcessing)}/>}
        {shown === "transcriptions" && <TranscriptList runs={dictationRuns} copy={copyText} query={query} empty={noTranscriptionsYet}/>}
        {shown === "commands" && <CommandHistory copy={copyText}/>}
        {shown === "saved" && <SavedCommands busy={busy} context={commandContext} execute={testRoutine!}/>}
        {shown === "dictionary" && dictionaryNote && <p className="notice" role="status">{dictionaryNote}</p>}
        {shown === "dictionary" && <Group footer={`Names and terms you use. When you say a word that sounds like one, Qwen3.5 4B decides from the sentence whether you meant it, and the Dictionary spelling is used. A word with app icons is used only when you dictate in those apps; a word without icons is used in every app.`}>
          <Row title="Use dictionary"><input aria-label="Use dictionary" type="checkbox" role="switch" checked={view.dictionaryEnabled} disabled={busy} onChange={e => preference("dictionaryEnabled", e.target.checked)}/></Row>
          {view.dictionaryEnabled && <DictionaryEditor text={view.dictionary} apps={view.dictionaryApps} runs={dictationRuns} disabled={busy} onChange={saveDictionary}/>}
        </Group>}
        {shown === "triggers" && <Group footer="Your own names for links, apps and rooms. They work right away in commands."><InventoryPanel busy={busy}/></Group>}
        {shown === "settings" && <>
          {activeCommand.current && <Group><Row as="div" title="Command in progress" detail={view.message}><button aria-label="Cancel command" onClick={()=>void cancel()}>Cancel</button></Row></Group>}
          <Group title="General">
            <Row title="Open at login" detail={loginItemError ?? (loginItem === "requiresApproval" ? `Allow ${productName} in System Settings → General → Login Items.` : undefined)}><input aria-label="Open at login" type="checkbox" role="switch" checked={loginItem === "enabled" || loginItem === "requiresApproval"} disabled={!desktop} onChange={e => void toggleLoginItem(e.target.checked)}/></Row>
            <Row as="div" title="Dictation shortcut" detail={shortcutDetail}>
              {recorded && !recorder.recording && <select aria-label="Start dictation by" value={recorded.mode} disabled={active} onChange={e => void recorder.use(withMode(view.shortcut, e.target.value as "double" | "hold" | "press"))}>{(recorded.modifier ? [["double", "Double-tap"], ["hold", "Hold"]] : [["press", "Press"], ["hold", "Hold"]]).map(([key, label]) => <option key={key} value={key}>{label}</option>)}</select>}
              <button aria-label="Dictation shortcut" className={`shortcut-field${recorder.recording ? " recording" : ""}`} disabled={active || !desktop} onClick={() => recorder.recording ? recorder.cancel() : void recorder.start()}>{recorder.recording ? "Press keys…" : recorded ? shortcutKeys(view.shortcut) : "Record shortcut"}</button>
              {recorded && !recorder.recording && <button aria-label="Turn off dictation shortcut" title="Turn off" disabled={active} onClick={() => chooseShortcut("off")}>Off</button>}
            </Row>
            <Row title="Sounds" detail="Short cues when recording starts and stops"><input aria-label="Sounds" type="checkbox" role="switch" checked={view.recordingSounds} onChange={e => preference("recordingSounds", e.target.checked)}/></Row>
            {<Row title="Stream text" detail="Shows words here, and on the recording pill, while you dictate. A pause brings the next phrase. The paste at the end is still the whole dictation."><input aria-label="Stream text" type="checkbox" role="switch" checked={view.streamText} onChange={e => preference("streamText", e.target.checked)}/></Row>}
            {view.postProcessing !== "none" && <Row title="Sentence rewrite" detail="Qwen rewrites each sentence: punctuation, and words that do not fit, like “the maine branch”. Off: Qwen only checks Dictionary words."><input aria-label="Sentence rewrite" type="checkbox" role="switch" checked={view.rewrite} disabled={busy} onChange={e => { preference("rewrite", e.target.checked); if (ref.current.loaded) void loadCleanup(view.postProcessing, e.target.checked); }}/></Row>}
            {view.postProcessing !== "none" && view.rewrite && <Row title="Paragraphs and lists" detail="Qwen lays out what you dictate in paragraphs and lists, on the Operator server or this Mac."><select aria-label="Paragraphs and lists" value={view.layout} onChange={e => { localStorage.setItem("operator.layout", JSON.stringify(e.target.value)); patch({ layout: e.target.value as LayoutMode }); }}><option value="off">Off</option><option value="apps">In chosen apps</option><option value="everywhere">Everywhere</option></select></Row>}
            {view.postProcessing !== "none" && view.rewrite && view.layout === "apps" && <Row as="div" title="Apps with paragraphs and lists" detail="Where your dictation is laid out, by the app you dictate in."><AppsChooser apps={view.layoutApps} runs={dictationRuns} label="Apps with paragraphs and lists" onChange={apps => { localStorage.setItem("operator.layoutApps", JSON.stringify(apps)); patch({ layoutApps: apps }); }}/></Row>}
            <Row title="Microphone" detail={microphoneHint}><select aria-label="Microphone" value={view.microphone} disabled={busy} onChange={e => chooseMicrophone(e.target.value)}><option value="">{defaultMicrophone ? `System default (${defaultMicrophone.name})` : "System default"}</option>{view.microphones.map(device => <option key={device.uid} value={device.uid}>{device.name}{device.bluetooth ? " · Bluetooth" : ""}</option>)}{view.microphone && !chosenMicrophone && <option value={view.microphone}>{view.microphoneName || "Saved microphone"} · not connected</option>}</select></Row>
          </Group>
          <Group title="Screen context" footer={view.screenContext ? <>Text stays on this Mac and secure fields are skipped. Turn this off for sensitive content. {contextStatus}</> : undefined}>
            <Row title="Use screen context" detail="Reads the window you dictate into to help with names"><input aria-label="Use screen context" type="checkbox" role="switch" checked={view.screenContext} disabled={busy} onChange={e => preference("screenContext", e.target.checked)}/></Row>
            {view.screenContext && <Row title="Screen recording permission" detail={view.permissions.screenCapture ? "Allowed. Turn off in System Settings." : "Needed to read the focused window"}><input aria-label="Screen recording permission" type="checkbox" role="switch" checked={view.permissions.screenCapture} disabled={busy} onChange={() => void send("native", {action:"screenPermission"})}/></Row>}
            {view.screenContext && (view.lastScreenContext?.prompt || view.lastScreenContext?.capturedText) && <Disclosure title="Last context sent to Whisper" detail={view.lastScreenContext.source ? `Source: ${view.lastScreenContext.source}` : undefined}>
              <label className="field">Text read from the screen<textarea aria-label="Last screenshot OCR text" readOnly rows={5} value={view.lastScreenContext.capturedText || "No text captured"}/></label>
              <label className="field">Words chosen<textarea aria-label="Last screen context sent to Whisper" readOnly rows={3} value={view.lastScreenContext.text || "None"}/></label>
              <label className="field">Full prompt, including dictionary<textarea aria-label="Last full Whisper prompt" readOnly rows={4} value={view.lastScreenContext.prompt}/></label>
              <p className="meta">Kept in memory until the next dictation. Never saved.</p>
            </Disclosure>}
          </Group>
          {<Group title="Commands" footer={!commandsOn ? "Open apps, arrange windows, switch rooms and open links by voice." : "Commands run on this Mac. Anything Operator does not recognize is pasted as dictation."}>
            <Row title="Use commands" detail="Press right ⌥ + right ⌘ together and say what to do"><input aria-label="Use commands" type="checkbox" role="switch" checked={commandsOn} onChange={e => preference("voiceCommands", e.target.checked)}/></Row>
          </Group>}
          {<Group title="Operator server" footer={view.server.enabled
            ? "Connect over WireGuard: it encrypts the recordings and text on the way. When the server cannot be reached, this Mac transcribes."
            : "Run the speech models on another computer, such as one with a GPU. This Mac takes over when it cannot be reached."}>
            <Row title="Use an Operator server" detail={serverStatusText(view.server, view.serverStatus) || undefined}><input aria-label="Use an Operator server" type="checkbox" role="switch" checked={view.server.enabled} disabled={!desktop} onChange={e => saveServer({ ...view.server, enabled: e.target.checked })}/></Row>
            {view.server.enabled && <>
              {view.server.account
                ? <Row title="Signed in" detail={[view.server.account.user, view.server.account.team, view.server.account.device].filter(Boolean).join(" · ")}>
                    <button aria-label="Sign out of the Operator platform" onClick={() => void signOut()}>Sign out</button></Row>
                : <Row title="Platform" detail={signIn?.code ? <>Approve code <code>{signIn.code}</code> in your browser.</> : signIn?.error ?? "The Operator platform's web address. Sign in opens it in your browser."}>
                    <span className="server-signin">
                      <input aria-label="Operator platform" className="server-field" spellCheck={false} placeholder="https://operator.example.com" value={serverDraft.platform} disabled={!!signIn && !signIn.error}
                        onChange={e => setServerDraft(draft => ({ ...draft, platform: e.target.value }))} onKeyDown={e => { if (e.key === "Enter" && serverDraft.platform.trim()) void startSignIn(); }}/>
                      {signIn && !signIn.error
                        ? <button onClick={cancelSignIn}>Cancel</button>
                        : <button className="primary" disabled={!serverDraft.platform.trim() || !desktop} onClick={() => void startSignIn()}>Sign in</button>}
                    </span></Row>}
              <Row title="Address" detail="The server's WireGuard address, such as 192.0.2.7:12330. Separate more addresses with commas; they are tried in order.">
                <input aria-label="Operator server address" className="server-field" spellCheck={false} placeholder="192.0.2.7:12330" value={serverDraft.addresses}
                  onChange={e => setServerDraft(draft => ({ ...draft, addresses: e.target.value }))} onBlur={commitServerDraft} onKeyDown={e => { if (e.key === "Enter") (e.target as HTMLInputElement).blur(); }}/></Row>
              <Row as="div" title="Test connection" detail={view.serverTest && !view.serverTest.result ? "Testing…" : "Checks each address, this Mac's token and the GPU, and where dictation runs now."}>
                <button aria-label="Test the Operator server connection" disabled={!desktop || !view.server.token.trim() || (!!view.serverTest && !view.serverTest.result)} onClick={testServer}>Test</button></Row>
              {view.serverTest?.result && serverTestRows(view.serverTest.result, view.server, view.serverStatus, view.runs.find(run => run.server)?.server).map((row, index) =>
                <Row as="div" key={index} title={row.title} detail={row.detail}><StatusIcon tone={row.tone} label={{ success: "Works", failed: "Failed", neutral: "Note" }[row.tone]}/></Row>)}
            </>}
          </Group>}
          <Group title="Local API" footer={apiEnabled ? <>Websites are matched by their origin. A pattern such as *.abc.test covers x.abc.test and y.x.abc.test, not abc.test itself; a host without a scheme, such as abc.test, covers http and https on any port. Denied websites stay blocked until {productName} quits.</> : undefined}>
            <Row title="Local API" detail={apiEnabled ? apiUrl : "Let scripts and websites you allow start and stop dictation"}><input aria-label="Local API" type="checkbox" role="switch" checked={apiEnabled} disabled={apiSaving || !desktop} onChange={e => void toggleApi(e.target.checked)}/></Row>
            {apiEnabled && <Row title="Port" detail={portError || `Default ${defaultPort}.`}><input aria-label="Local API port" className="port-field" inputMode="numeric" value={portDraft} disabled={apiSaving || !desktop}
              onChange={e => setPortDraft(e.target.value.replace(/\D/g, "").slice(0, 5))} onBlur={() => void choosePort()} onKeyDown={e => { if (e.key === "Enter") (e.target as HTMLInputElement).blur(); }}/></Row>}
            {apiEnabled && <ApiWebsites/>}
          </Group>
          <Group title="About"><About server={serverReady(view.server) ? view.serverStatus?.name ?? view.server.addresses.split(",")[0].trim() : undefined}/></Group>
        </>}
      </SectionBoundary></div>
    </main>
  </div>;
}
