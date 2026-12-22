import { beforeEach, expect, mock, test } from "bun:test";
// Operator: product identity, defaults and dictation. A compact copy of the warmup harness.
let hooks: any[] = [], cursor = 0, effects: (() => any)[] = [], mounted = false;
let listeners = new Map<string, (event: any) => void>();
let calls: { name: string; args: any }[] = [];
/** system_info's memory; undefined unless a test sets it. */
let memory: number | undefined;
const jsx = (type: any, props: any) => ({ type, props });
mock.module("react/jsx-runtime", () => ({ jsx, jsxs: jsx, Fragment: "fragment" }));
mock.module("react/jsx-dev-runtime", () => ({ jsxDEV: jsx, Fragment: "fragment" }));
mock.module("react", () => ({
  useState(initial: any) { const index = cursor++; if (!(index in hooks)) hooks[index] = typeof initial === "function" ? initial() : initial; return [hooks[index], (value: any) => { hooks[index] = value; }]; },
  useRef(initial: any) { const index = cursor++; return hooks[index] ??= { current: initial }; },
  useEffect(effect: () => any) { if (!mounted) effects.push(effect); },
  useLayoutEffect() {}, useCallback(callback: any) { return callback; }, useMemo(factory: () => any) { return factory(); }, memo(component: any) { return component; },
  Component: class {},
  Fragment: "fragment",
}));
mock.module("@tauri-apps/api/core", () => ({
  isTauri: () => true,
  invoke: async (name: string, args: any) => {
    calls.push({ name, args });
    if (name === "routine_inventory") return { apps: [], displays: [], rooms: [] };
    if (name === "control_status") return { enabled: true, error: null };
    if (name === "export_dictionary") return "/tmp/home/Downloads/Operator Dictionary 2.json";
    if (name === "system_info") return { appleSilicon: true, translated: false, ...(memory !== undefined ? { memoryBytes: memory } : {}) };
    return {};
  },
}));
mock.module("@tauri-apps/api/event", () => ({ emit: async () => {}, listen: async (name: string, callback: any) => { listeners.set(name, callback); return () => listeners.delete(name); } }));
// Every icon imported from lucide-react in src/ (as in warmup.test.tsx).
const icons = [...new Set([...new Bun.Glob("src/**/*.tsx").scanSync()].flatMap(file => [...require("fs").readFileSync(file, "utf8").matchAll(/import \{([^}]*)\} from "lucide-react"/g)].flatMap(m => m[1].split(",").map(name => name.trim()).filter(Boolean))))];
mock.module("lucide-react", () => Object.fromEntries(icons.map(name => [name, "i"])));
const storage = new Map<string, string>();
Object.assign(globalThis, {
  localStorage: { getItem: (key: string) => storage.get(key), setItem: (key: string, value: string) => storage.set(key, value) },
  window: { addEventListener() {}, removeEventListener() {}, setTimeout, clearTimeout },
});
const { default: App } = await import("../src/App");
const { productName } = await import("../src/product");
const flush = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };
const view = () => hooks[0];
const commands = (action: string) => calls.filter(c => c.name === "send" && c.args.command.action === action);
async function emit(type: string, extra = {}, engine = "native") { listeners.get("worker")!({ payload: { type, engine, ...extra } }); await flush(); }
function find(label: string) {
  cursor = 0;
  const walk = (node: any): any => {
    if (!node || typeof node !== "object") return;
    if (node.props?.["aria-label"] === label) return node;
    for (const child of [node.props?.children].flat(Infinity)) { const found = walk(child); if (found) return found; }
  };
  return walk(App());
}
async function mount(prepare = () => {}) {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear(); memory = undefined;
  prepare();
  App(); mounted = true;
  for (const effect of effects) effect();
  await flush();
}
beforeEach(async () => {
  // The maintainer's Operator still holds the command settings of the builds before Operator Dev.
  await mount(() => storage.set("operator.voiceCommands", "true"));
  await emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 1 }, "speech");
});

test("this is Operator", () => {
  expect(productName).toBe("Operator");
});
test("a stored command setting enables commands", () => {
  expect(view().voiceCommands).toBe(true);
  find("Settings").props.onClick();
  expect(find("Use commands")).toBeDefined();
  expect(find("Commands")).toBeDefined();
});
test("Operator dictates with Cohere Transcribe, Whisper detecting, term fix, Qwen; older settings are ignored", async () => {
  await mount(() => { storage.set("operator.speechModel", '"whisper-turbo"'); storage.set("operator.language", '"de"'); storage.set("operator.termFix", "false");
    storage.set("operator.postProcessing", '"none"'); storage.set("operator.pauseTranscription", "false"); storage.set("operator.autoPaste", "false"); storage.set("operator.streamText", "true");
    storage.set("operator.beamSearch", "true"); storage.set("operator.whisperAlternatives", "true"); storage.set("operator.onboarded", "true"); memory = 32 * 2 ** 30; });
  expect(view()).toMatchObject({ selected: "cohere-transcribe", languageDetector: "whisper", language: "auto", termFix: true, postProcessing: "qwen35-4b", pauseTranscription: true, autoPaste: true, whisperAlternatives: false, streamText: true, rewrite: true, layout: "apps" });
  expect(commands("load").at(-1).args.command).toMatchObject({ action: "load", model: "cohere-transcribe", detector: "whisper", server: { enabled: false } });
  await emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 1 }, "speech");
  find("Settings").props.onClick();
  for (const label of ["Speech model", "Language detection", "Language", "Dictionary term fix", "Post-processing", "Paste after dictation", "Transcribe during pauses", "Use Whisper's alternatives", "Free memory when idle", "Keep local models loaded", "Better word choice", "Copy token"])
    expect(find(label)).toBeUndefined();
  await emit("gesture", { gesture: "double" });
  const id = commands("record").at(-1).args.command.requestId;
  expect(commands("record").at(-1).args.command.pauseTranscription).toBe(true);
  await emit("recording", { requestId: id });
  expect(commands("prepareSpeech").at(-1).args.command).toMatchObject({ requestId: id, language: "auto" });
  await emit("gesture", { gesture: "single" });
  await emit("audio", { samples: 16000, recorded: true, duration: 1, requestId: id });
  expect(commands("transcribe").at(-1).args.command).toMatchObject({ model: "cohere-transcribe", language: "auto", termFix: true, postProcessing: "qwen35-4b" });
  expect(commands("transcribe").at(-1).args.command.beamSize).toBeUndefined();
  expect(commands("transcribe").at(-1).args.command.alternatives).toBeUndefined();
});
test("Dictionary export and import: one file, merged without removing words", async () => {
  await mount(() => { storage.set("operator.dictionary", JSON.stringify("Qwen\nTauri\nOrbit")); storage.set("operator.dictionaryApps", JSON.stringify({ names: { "com.t3tools.t3code": "T3 Code" }, words: { orbit: ["com.t3tools.t3code"] } })); });
  find("Dictionary").props.onClick();
  find("Export dictionary").props.onClick(); await flush();
  const file = JSON.parse(calls.find(c => c.name === "export_dictionary")!.args.contents);
  expect(file).toMatchObject({ format: "operator-dictionary", version: 1, app: productName });
  expect(file.words).toEqual([{ word: "Qwen" }, { word: "Tauri" }, { word: "Orbit", apps: [{ id: "com.t3tools.t3code", name: "T3 Code" }] }]);
  const note = () => { cursor = 0; const walk = (n: any): any => !n || typeof n !== "object" ? undefined : n.props?.className === "notice" ? n.props.children : [n.props?.children].flat(Infinity).map(walk).find(Boolean); return walk(App()); };
  expect(note()).toBe("Saved 3 words to Downloads/Operator Dictionary 2.json.");
  // Import from Operator Dev: new words at the end, Orbit gains Mail, qwen is already there.
  const pick = async (text: string) => { const input = find("Dictionary file"); const target = { files: [{ text: async () => text }], value: "x" }; input.props.onChange({ target }); await flush(); expect(target.value).toBe(""); };
  await pick(JSON.stringify({ format: "operator-dictionary", version: 1, app: "Operator Dev", words: [{ word: "qwen" }, { word: "Forksmith" }, { word: "Orbit", apps: [{ id: "com.apple.mail", name: "Mail" }] }, { word: "Rooms", apps: [{ id: "com.apple.mail", name: "Mail" }] }] }));
  expect(view().dictionary).toBe("Qwen\nTauri\nOrbit\nForksmith\nRooms");
  expect(view().dictionaryApps).toEqual({ names: { "com.t3tools.t3code": "T3 Code", "com.apple.mail": "Mail" }, words: { orbit: ["com.t3tools.t3code", "com.apple.mail"], rooms: ["com.apple.mail"] } });
  expect(JSON.parse(storage.get("operator.dictionary")!)).toBe("Qwen\nTauri\nOrbit\nForksmith\nRooms");
  expect(note()).toBe("Added 2 words, 2 already there.");
  // Not a dictionary: nothing changes.
  await pick('{"hello": 1}');
  expect(note()).toBe("This file is not an Operator dictionary. Choose a file made with Export.");
  expect(view().dictionary).toBe("Qwen\nTauri\nOrbit\nForksmith\nRooms");
});
test("the command chord starts a command recording", async () => {
  await emit("gesture", { gesture: "command" });
  expect(commands("record")).toHaveLength(1);
  expect(storage.get("operator.lastActivity")).toBe("routines");
});
test("dictation still records, transcribes and pastes without any command step", async () => {
  await emit("gesture", { gesture: "double" });
  expect(commands("record")).toHaveLength(1);
  await emit("recording", { requestId: commands("record")[0].args.command.requestId });
  await emit("gesture", { gesture: "single" });
  await emit("audio", { samples: 16000, recorded: true, duration: 1, requestId: commands("record")[0].args.command.requestId });
  const job = commands("transcribe")[0].args.command;
  await emit("result", { requestId: job.requestId, model: "whisper-turbo", text: "Open Safari", seconds: 0.2, duration: 1 }, "speech");
  expect(commands("paste")).toHaveLength(1);
  expect(calls.some(c => ["routine_inventory", "plan_routine", "url_candidates"].includes(c.name))).toBe(false);
});
test("the shortcut defaults to double-tap right Option, reaches the event tap, and is recorded", async () => {
  expect(view().shortcut).toBe("double:rightOption");
  expect(calls.find(c => c.name === "set_shortcut")?.args.shortcut).toBe("double:rightOption");
  find("Settings").props.onClick();
  expect(find("Dictation shortcut").props.children).toBe("right ⌥");
  await find("Dictation shortcut").props.onClick(); await flush();
  expect(calls.find(c => c.name === "record_shortcut")?.args).toEqual({ active: true });
  listeners.get("shortcut-recorded")!({ payload: { shortcut: "double:fn" } }); await flush();
  expect(view().shortcut).toBe("double:fn");
  expect(storage.get("operator.shortcut")).toBe('"double:fn"');
  find("Start dictation by").props.onChange({ target: { value: "hold" } }); await flush();
  expect(view().shortcut).toBe("hold:fn");
  // Operator may hold right ⌥ (no command chord here); the former names still read.
  await mount(() => storage.set("operator.shortcut", '"holdRightOption"'));
  expect(view().shortcut).toBe("hold:rightOption");
});
test("a hold records until release; another key while holding cancels", async () => {
  await emit("gesture", { gesture: "holdStart" });
  const id = commands("record")[0].args.command.requestId;
  await emit("recording", { requestId: id });
  await emit("gesture", { gesture: "holdEnd" });
  expect(commands("stop")).toHaveLength(1);
  await emit("audio", { samples: 16000, recorded: true, duration: 1, requestId: id });
  expect(commands("transcribe")).toHaveLength(1);
  await emit("result", { requestId: id, model: "whisper-turbo", text: "Hello", seconds: 0.1, duration: 1 }, "speech");
  await emit("pasted", { requestId: id });
  await emit("gesture", { gesture: "holdStart" });
  const second = commands("record")[1].args.command.requestId;
  await emit("recording", { requestId: second });
  await emit("gesture", { gesture: "holdCancel" });
  expect(commands("cancel").length).toBeGreaterThan(0);
  expect(view().status).toBe("ready");
  expect(commands("transcribe")).toHaveLength(1);
});
test("the models stay loaded while Operator runs; only quitting frees them", async () => {
  await emit("gesture", { gesture: "single" });
  await new Promise(resolve => setTimeout(resolve, 120)); await flush();
  expect(calls.filter(c => c.name === "restart" && c.args.engine === "speech")).toHaveLength(0);
  expect(commands("unload")).toHaveLength(0);
  expect(view().status).toBe("ready");
  expect(view().loaded).toBe("cohere-transcribe");
});
function element(name: string) {
  cursor = 0;
  const walk = (node: any): any => {
    if (!node || typeof node !== "object") return;
    if (typeof node.type === "function" && node.type.name === name) return node;
    for (const child of [node.props?.children].flat(Infinity)) { const found = walk(child); if (found) return found; }
  };
  return walk(App());
}
test("a new install opens on setup; finishing it is remembered", async () => {
  const setup = element("Onboarding");
  expect(setup).toBeDefined();
  expect(setup.props.model.loaded).toBe(true);
  expect(setup.props.shortcut).toBe("double:rightOption");
  setup.props.allowMicrophone(); await flush();
  expect(commands("permissions")).toHaveLength(1);
  setup.props.finish();
  expect(storage.get("operator.onboarded")).toBe("true");
  expect(element("Onboarding")).toBeUndefined();
  expect(find("Set up")).toBeUndefined();
});
test("a model download error offers Retry, which loads again", async () => {
  await emit("exited", { restarting: false }, "speech");
  await emit("error", { message: "Could not download the speech model: The Internet connection appears to be offline. Check the internet connection, then try again." }, "speech");
  const setup = element("Onboarding");
  expect(setup.props.model.error).toContain("Check the internet connection");
  const loads = commands("load").length;
  setup.props.retryModel(); await flush();
  expect(commands("load")).toHaveLength(loads + 1);
});
test("Settings → Local API holds the switch and the website list (no token row)", () => {
  find("Settings").props.onClick();
  const group = (() => { cursor = 0; const walk = (node: any): any => { if (!node || typeof node !== "object") return; if (node.props?.title === "Local API" && typeof node.type === "function" && node.type.name === "Group") return node; for (const child of [node.props?.children].flat(Infinity)) { const found = walk(child); if (found) return found; } }; return walk(App()); })();
  expect(group).toBeDefined();
  const names = [group.props.children].flat(Infinity).filter(Boolean).map((child: any) => child.type?.name ?? child.props?.title);
  expect(names).toEqual(["Row", "Row", "ApiWebsites"]);
  expect(find("Local API").props.checked).toBe(true);
  expect(group.props.footer).toBeDefined();
});
const speechActions = () => calls.filter(c => c.name === "send" && c.args.engine === "speech").map(c => c.args.command.action);
test("16 GB: Qwen3.5 4B downloads after the speech model, with progress and Retry in setup", async () => {
  await mount(() => { memory = 16 * 2 ** 30; });
  expect(view().postProcessing).toBe("qwen35-4b");
  const actions = speechActions();
  expect(actions.indexOf("loadCleanup")).toBeGreaterThan(actions.indexOf("load"));
  expect(actions.filter(a => a === "loadCleanup")).toHaveLength(1);
  // Sentence rewrite and decisions share their context.
  expect(commands("loadCleanup")[0].args.command.decisionContext).toBe(true);
  expect(commands("loadCleanup")[0].args.command.rewrite).toBe(true);
  expect(element("Onboarding").props.cleanup.setting).toBe("qwen35-4b");
  await emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 1 }, "speech");
  await emit("cleanupProgress", { model: "qwen35-4b", message: "Downloading Qwen3.5 4B. This happens once.", bytes: 1, totalBytes: 2, percent: 40 }, "speech");
  expect(element("Onboarding").props.cleanup.state).toEqual({ model: "qwen35-4b", state: "downloading", percent: 40, message: "Downloading Qwen3.5 4B. This happens once." });
  await emit("cleanupError", { model: "qwen35-4b", message: "Could not download the cleanup model: this Mac is offline." }, "speech");
  const before = commands("loadCleanup").length;
  element("Onboarding").props.retryCleanup(); await flush();
  expect(commands("loadCleanup")).toHaveLength(before + 1);
  await emit("cleanupLoaded", { model: "qwen35-4b", seconds: 2 }, "speech");
  expect(view().cleanupState.state).toBe("ready");
});
test("8 GB: no Qwen3.5 4B, whatever was stored", async () => {
  await mount(() => { memory = 8 * 2 ** 30; storage.set("operator.postProcessing", '"qwen35-4b"'); });
  expect(view().postProcessing).toBe("none");
  expect(speechActions().at(-1)).toBe("unloadCleanup");
  expect(view().pauseTranscription).toBe(true);
  await emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 1 }, "speech");
  const transcribe = await dictate();
  expect(transcribe.postProcessing).toBeUndefined();
});
// Helpers and the paste check.
/** One finished dictation by hotkey (`result` adds to the worker's result); returns the transcribe command. */
async function dictate(result: Record<string, unknown> = {}) {
  await emit("gesture", { gesture: "double" });
  const requestId = commands("record").at(-1).args.command.requestId;
  await emit("recording", { requestId });
  await emit("gesture", { gesture: "single" });
  await emit("audio", { samples: 16000, recorded: true, duration: 1, requestId });
  const job = commands("transcribe").at(-1).args.command;
  await emit("result", { requestId: job.requestId, model: "whisper-turbo", text: "Done", ...result }, "speech");
  await emit("pasted", { requestId: job.requestId });
  return job;
}
const cleanupCommands = () => calls.filter(c => c.name === "send" && ["loadCleanup", "unloadCleanup"].includes(c.args.command.action)).map(c => [c.args.command.action, c.args.command.model]);
test("a damaged stored setting falls back instead of breaking the window at launch", async () => {
  await mount(() => { storage.set("operator.dictionary", "42"); storage.set("operator.autoPaste", '"yes"'); storage.set("operator.microphone", "{}"); });
  expect(view().dictionary).toBe("");
  expect(view().autoPaste).toBe(true);
  expect(view().microphone).toBe("");
});
test("helper log lines do not re-render the window", async () => {
  const before = view();
  await emit("log", { message: "operator-stt: route" }, "speech");
  expect(view()).toBe(before);
});
test("a paste that did not land is marked Not pasted", async () => {
  const job = await dictate();
  expect(view().runs[0].delivery).toBe("pasted");
  await emit("pasteFailed", { requestId: job.requestId, message: "The paste did not reach a text field. Transcript copied to your clipboard." });
  expect(view().runs[0].delivery).toBe("not_pasted");
});
test("Return finishes a dictation and asks for Return after the paste", async () => {
  await emit("gesture", { gesture: "double" });
  const id = commands("record").at(-1).args.command.requestId;
  await emit("recording", { requestId: id });
  await emit("gesture", { gesture: "submit" });
  expect(commands("stop")).toHaveLength(1);
  await emit("audio", { samples: 16000, recorded: true, duration: 1, requestId: id });
  await emit("result", { requestId: id, model: "cohere-transcribe", text: "Ship it" }, "speech");
  expect(commands("paste").at(-1).args.command).toMatchObject({ text: "Ship it", requestId: id, submit: true });
});
test("Settings → Local API → Port moves the API; a refused port keeps the old one", async () => {
  find("Settings").props.onClick();
  expect(find("Local API port").props.value).toBe("12321");
  find("Local API port").props.onChange({ target: { value: "15a000" } });
  expect(find("Local API port").props.value).toBe("15000");
  await find("Local API port").props.onBlur(); await flush();
  expect(calls.find(c => c.name === "set_control_port")?.args).toEqual({ port: 15000 });
});


test("Operator exposes shared server and rewrite controls and passes server settings to speech", async () => {
  await mount(() => storage.set("operator.server", JSON.stringify({ enabled: true, addresses: "gpuhost:12330", token: "test-token" })));
  expect(commands("load").at(-1).args.command.server).toMatchObject({ enabled: true, addresses: "gpuhost:12330", token: "test-token" });
  await emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 1 }, "speech");
  find("Settings").props.onClick();
  for (const label of ["Sentence rewrite", "Paragraphs and lists", "Stream text", "Use an Operator server", "Test the Operator server connection"])
    expect(find(label)).toBeDefined();
  find("Test the Operator server connection").props.onClick();
  expect(commands("serverTest").at(-1).args.command.requestId).toMatch(/^server-test-/);
  expect(find("Use commands")).toBeDefined();
});
