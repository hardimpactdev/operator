import { beforeEach, expect, mock, test } from "bun:test";

// Exercise the real coordinator with controlled worker timing. No microphone,
// model download, clipboard, or native shortcuts are used by these tests.
let hooks: any[] = [], cursor = 0, effects: (() => any)[] = [], mounted = false;
let listeners = new Map<string, (event: any) => void>();
let calls: { name: string; args: any }[] = [];
let failLoad = false;
let planner: () => Promise<any> = async () => { throw new Error("Planner unavailable"); };
let navigationOutcome: any = {status:"success",code:"app_focused",message:"Verified"};
let inventoryFails = false;
let inventoryGate: Promise<void> | undefined;
let urlCandidates: string[] = [];
const jsx = (type: any, props: any) => ({ type, props });
mock.module("react/jsx-runtime", () => ({ jsx, jsxs: jsx, Fragment: "fragment" }));
mock.module("react/jsx-dev-runtime", () => ({ jsxDEV: jsx, Fragment: "fragment" }));
mock.module("react", () => ({
  useState(initial: any) {
    const index = cursor++;
    if (!(index in hooks)) hooks[index] = typeof initial === "function" ? initial() : initial;
    // As React: a function is an updater of the current state.
    return [hooks[index], (value: any) => { hooks[index] = typeof value === "function" ? value(hooks[index]) : value; }];
  },
  useRef(initial: any) {
    const index = cursor++;
    return hooks[index] ??= { current: initial };
  },
  useEffect(effect: () => any) { if (!mounted) effects.push(effect); },
  useLayoutEffect() {},
  useCallback(callback: any) { return callback; },
  useMemo(factory: () => any) { return factory(); },
  memo(component: any) { return component; },
  Component: class {},
  Fragment: "fragment",
}));
mock.module("@tauri-apps/api/core", () => ({
  isTauri: () => true,
  invoke: async (name: string, args: any) => {
    calls.push({ name, args });
    if (name === "send" && ["ensureAppControl","positionNavigationWindow","openNavigationURL","manageNavigationApp"].includes(args?.command?.action) && navigationOutcome) {
      queueMicrotask(() => listeners.get("navigation-result")?.({payload:{...navigationOutcome, requestId:args.command.requestId}}));
    }
    if (failLoad && args?.command?.action === "load") throw new Error("Load send failed");
    if (name === "plan_routine") return planner();
    if (name === "routine_inventory" && inventoryFails) throw new Error("Inventory unavailable");
    if (name === "routine_inventory" && inventoryGate) await inventoryGate;
    if (name === "url_candidates") return urlCandidates;
    if (name === "routine_inventory") return { apps: [{id:"com.t3tools.t3code",name:"T3 Code",aliases:["T3","D3","T3 Code","D3 Code"]}], displays:[{id:"1",name:"Test",contains_pointer:true,primary:true,builtin:true,x:0,y:0,width:1512,height:982},{id:"2",name:"Pro Display XDR",primary:false,builtin:false,x:1512,y:0,width:3008,height:1692}], rooms:[{slug:"orbit",name:"Orbit",aliases:[]}] };
    if (name === "control_status") return { enabled: true, error: null };
    if (name === "server_token") return keychainToken;
    if (name === "switch_room") return { version: 1, status: "completed", room: args.room, message: `Entered ${args.room}` };
    return {};
  },
}));
mock.module("@tauri-apps/api/event", () => ({
  emit: async () => {},
  listen: async (name: string, callback: any) => {
    listeners.set(name, callback);
    return () => listeners.delete(name);
  },
}));
// Every icon imported from lucide-react in src/ (regenerate when adding icons).
mock.module("lucide-react", () => Object.fromEntries(["AppWindow", "AudioLines", "BookOpenText", "Bookmark", "Check", "ChevronRight", "ChevronsUpDown", "Circle", "ClipboardList", "ListChecks", "Command", "Copy", "Ellipsis", "Globe", "Minus", "Plus", "RefreshCw", "Search", "Settings2", "Square", "Trash2", "X", "Zap"].map(name => [name, "i"])));
const storage = new Map<string, string>();
/** A signed-in device's token, as the Keychain gives it (`server_token`). */
let keychainToken: string | null = null;
Object.assign(globalThis, {
  localStorage: { getItem: (key: string) => storage.get(key), setItem: (key: string, value: string) => storage.set(key, value) },
  window: { addEventListener() {}, removeEventListener() {}, setTimeout() { return 0; }, clearTimeout() {}, setInterval() { return 0; }, clearInterval() {} },
});
const { default: App } = await import("../src/App");
const { routeLine } = await import("../src/TranscriptList");
const { modelSize } = await import("../src/models");
const flush = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };
const view = () => hooks[0];
const commands = (action: string) => calls.filter(c => c.name === "send" && c.args.command.action === action);
async function emit(type: string, extra = {}, engine = "native") {
  listeners.get("worker")!({ payload: { type, engine, ...extra } });
  await flush();
}
async function control(action: string, id = action, paste = false) {
  listeners.get("dictation-control")!({ payload: { action, id, paste, expires: Date.now() + 3000 } });
  await flush();
}
// Operator: Cohere Transcribe writes, Whisper Turbo detects the language.
const loaded = () => emit("loaded", { model: "cohere-transcribe", detector: "whisper", seconds: 3 }, "speech");
// A finished recording: 16,000 samples kept in memory under the recording's request ID.
const audio = (extra: Record<string, unknown> = {}) => emit("audio", { samples: 16000, recorded: true, duration: 1, ...extra });
const releases = () => commands("releaseAudio").map(c => c.args.command.requestId);
function button(label: string) {
  cursor = 0;
  const walk = (node: any): any => {
    if (!node || typeof node !== "object") return;
    if (node.props?.["aria-label"] === label || node.props?.className === label) return node;
    for (const child of [node.props?.children].flat(Infinity)) {
      const found = walk(child); if (found) return found;
    }
  };
  return walk(App());
}
beforeEach(async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear(); failLoad = false; navigationOutcome = {status:"success",code:"app_focused",message:"Verified"}; inventoryFails = false; inventoryGate = undefined; urlCandidates = [];
  App(); mounted = true;
  for (const effect of effects) effect();
  await flush();
  expect(view().status).toBe("loading");
});
test("cold recording starts immediately; readiness during capture does not end it", async () => {
  await control("start");
  expect(commands("record")).toHaveLength(1);
  expect(view().status).toBe("arming");
  await loaded();
  expect(view().status).toBe("arming");
  await emit("recording");
  await loaded();
  expect(view().status).toBe("recording");
  await control("start");
  expect(commands("record")).toHaveLength(1);
  await control("stop"); await audio();
  expect(commands("transcribe")).toHaveLength(1);
  expect(commands("load")).toHaveLength(1);
});
test("short recording waits in processing, then transcribes once", async () => {
  await control("start"); await emit("recording"); await control("stop"); await audio();
  expect(view().status).toBe("transcribing");
  expect(commands("transcribe")).toHaveLength(0);
  await loaded(); await loaded();
  expect(view().status).toBe("transcribing");
  expect(commands("transcribe")).toHaveLength(1);
});
test("stop while microphone arms still finishes the recording", async () => {
  await control("start"); await control("stop"); await loaded(); await emit("recording");
  expect(commands("stop")).toHaveLength(1);
  expect(view().status).toBe("transcribing");
});
test("Escape while warming cancels capture; late audio cannot transcribe", async () => {
  await control("start"); await emit("gesture", { gesture: "escape" });
  await emit("cancelled"); await audio(); await loaded();
  expect(commands("cancel")).toHaveLength(1);
  expect(commands("transcribe")).toHaveLength(0);
  expect(view().status).toBe("ready");
});
test("cancel queued audio never resumes it when model readiness arrives", async () => {
  await control("start"); await emit("recording"); await control("stop"); await audio();
  button("Cancel").props.onClick(); await flush(); await loaded();
  expect(commands("transcribe")).toHaveLength(0);
});
test("completion waits across warmup and only succeeds after matching paste", async () => {
  await control("start"); await emit("recording"); await control("stopAndWait", "completion"); await audio();
  const replies = () => calls.filter(c => c.name === "control_reply" && c.args.id === "completion");
  expect(replies()).toHaveLength(0);
  await loaded();
  const job = commands("transcribe")[0].args.command;
  await emit("result", { requestId: "wrong", text: "ignore" }, "speech");
  expect(commands("paste")).toHaveLength(0);
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Hello" }, "speech");
  expect(replies()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
  await emit("pasted", { requestId: job.requestId });
  expect(replies()[0].args.result.code).toBe(200);
});
test("a load error during a recording keeps recording; the stop loads again and transcribes", async () => {
  await control("start"); await emit("recording");
  const id = commands("record")[0].args.command.requestId;
  await emit("error", { message: "Load failed" }, "speech");
  expect(commands("cancel")).toHaveLength(0);
  expect(view().status).toBe("recording");
  expect(view().error).toBe("Load failed");
  await control("stop"); await audio();
  expect(commands("load")).toHaveLength(2);
  await loaded();
  expect(commands("transcribe")[0].args.command.requestId).toBe(id);
});
test("a native error during arming still ends the recording", async () => {
  await control("start");
  await emit("error", { message: "No microphone is available." });
  expect(commands("cancel")).toHaveLength(1);
  expect(view().error).toBe("No microphone is available.");
});
test("the speech worker may stop three times during a recording; the fourth stop fails it", async () => {
  await loaded(); await control("start"); await emit("recording");
  for (let i = 0; i < 3; i++) {
    await emit("exited", {}, "speech");
    expect(commands("cancel")).toHaveLength(0);
    expect(view().status).toBe("recording");
    await loaded();
  }
  await emit("exited", {}, "speech");
  expect(commands("cancel")).toHaveLength(1);
  expect(view().error).toContain("kept stopping");
  await emit("cancelled"); await audio();
  expect(commands("transcribe")).toHaveLength(0);
  await control("start");
  expect(commands("record")).toHaveLength(2);
});
test("Escape early in a dictation drops it", async () => {
  await loaded(); await control("start"); await emit("recording");
  await emit("gesture", { gesture: "escape" });
  expect(commands("cancel")).toHaveLength(1);
  expect(commands("stop")).toHaveLength(0);
});
test("Escape after 20 s of dictation transcribes it into the history without pasting", async () => {
  await loaded(); await emit("gesture", { gesture: "double" }); await emit("recording");
  const id = commands("record")[0].args.command.requestId;
  const now = Date.now;
  Date.now = () => now() + 21_000;
  try { await emit("gesture", { gesture: "escape" }); } finally { Date.now = now; }
  expect(commands("cancel")).toHaveLength(0);
  expect(commands("stop")).toHaveLength(1);
  expect(view().status).toBe("transcribing");
  await audio({ requestId: id });
  await emit("result", { requestId: id, model: "cohere-transcribe", text: "Five minutes of thought" }, "speech");
  expect(view().runs[0].text).toBe("Five minutes of thought");
  expect(commands("paste")).toHaveLength(0);
  expect(view().status).toBe("ready");
  expect(view().message).toContain("history");
});
test("load failure while audio waits clears it and fails completion", async () => {
  await control("start"); await emit("recording"); await control("stopAndWait", "waiting-failure"); await audio();
  await emit("error", { message: "Could not prepare model" }, "speech"); await loaded();
  expect(commands("transcribe")).toHaveLength(0);
  const reply = calls.find(c => c.name === "control_reply" && c.args.id === "waiting-failure");
  expect(reply?.args.result.code).toBe(500);
});
test("failed load dispatch cancels capture and can retry", async () => {
  button("Cancel").props.onClick(); await flush();
  failLoad = true;
  await control("start");
  expect(commands("cancel")).toHaveLength(1);
  expect(view().status).toBe("idle");
  failLoad = false;
  await control("start");
  expect(commands("load")).toHaveLength(3);
  expect(view().status).toBe("arming");
});
test("no-paste choice survives waiting for the model", async () => {
  await control("start"); await emit("recording"); await control("stop"); await audio(); await loaded();
  const job = commands("transcribe")[0].args.command;
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Test" }, "speech");
  expect(commands("paste")).toHaveLength(0);
  expect(view().status).toBe("ready");
});
test("successive warm dictations dispatch immediately without loading again", async () => {
  await loaded();
  for (let i = 0; i < 3; i++) {
    await control("start", `warm-${i}`, true); await emit("recording"); await control("stop");
    // Check before yielding: warm audio must dispatch synchronously, without
    // waiting for another loaded event, timeout, or rendering pass.
    listeners.get("worker")!({ payload: { type: "audio", engine: "native", samples: 8000, recorded: true } });
    expect(commands("transcribe")).toHaveLength(i + 1);
    expect(commands("load")).toHaveLength(1);
    const job = commands("transcribe")[i].args.command;
    listeners.get("worker")!({ payload: { type: "result", engine: "speech", requestId: job.requestId, model: "cohere-transcribe", text: "Warm result" } });
    expect(view().runs[0].text).toBe("Warm result");
    expect(commands("paste")).toHaveLength(i + 1);
    await emit("pasted", { requestId: job.requestId });
    expect(view().loaded).toBe("cohere-transcribe");
  }
});

test("screen context survives model warmup and is never stored", async () => {
  await control("start"); await emit("recording"); await control("stop");
  expect(commands("record")[0].args.command.screenContext).toBe(false);
  await emit("audio", {samples:16000, recorded:true, context:"Queue workers and scheduling"});
  await loaded();
  expect(commands("transcribe")[0].args.command.context).toBe("Queue workers and scheduling");
  expect([...storage.values()].join("\n")).not.toContain("Queue workers");
  expect(commands("transcribe")[0].args.command.context).toBe("Queue workers and scheduling");
  const job = commands("transcribe")[0].args.command;
  await emit("result", {requestId:job.requestId, text:"Test", model:"cohere-transcribe"}, "speech");
  await control("start"); await emit("recording"); await control("stop"); await audio();
  expect(commands("transcribe")[1].args.command.context).toBe("");
});

test("screen-context evidence comes only from the matching worker result", async () => {
  await loaded(); await control("start"); await emit("recording"); await control("stop"); await audio();
  const evidence = {tokens:12, promptTokens:17, reason:"included"};
  await emit("result", {requestId:"stale", text:"Ignored", screenContext:evidence}, "speech");
  expect(view().lastScreenContext).toBeUndefined();
  const job = commands("transcribe")[0].args.command;
  await emit("result", {requestId:job.requestId, text:"Test", screenContext:evidence}, "speech");
  expect(view().lastScreenContext).toEqual(evidence);
});

test("enabled screen context is requested without a per-app allowlist", async () => {
  view().screenContext = true;
  await control("start");
  const command = commands("record")[0].args.command;
  expect(command.screenContext).toBe(true);
  expect(command.contextApps).toBeUndefined();
});

async function hotkeyResult(text = "Open Chrome", gesture = "command") {
  await loaded(); await emit("gesture", {gesture});
  await emit("recording"); await control("stop"); await audio();
  const requestId = commands("transcribe").at(-1)!.args.command.requestId;
  await emit("result", {requestId, model:"cohere-transcribe", text}, "speech");
  return requestId;
}
const settle = async () => { for (let i = 0; i < 10; i++) await flush(); };
const opened = () => calls.filter(c => c.name === "open_navigation_app");
const inventories = () => calls.filter(c => c.name === "routine_inventory");
test("a voice command runs locally without pasting", async () => {
  await hotkeyResult("Open T3"); await settle();
  expect(opened()).toHaveLength(1);
  expect(commands("paste")).toHaveLength(0);
  expect(view().status).toBe("ready");
});
test("command text no local rule matches is pasted as dictation", async () => {
  const requestId = await hotkeyResult("Hello there"); await settle();
  expect(opened()).toHaveLength(0);
  expect(commands("paste")[0].args.command.text).toBe("Hello there");
  expect(JSON.parse(storage.get("operator.commandHistory.v1")!).find((run:any) => run.id === requestId).status).toBe("dictation");
});
test("an unavailable app inventory falls back to paste", async () => {
  inventoryFails = true;
  await hotkeyResult("Open T3"); await settle();
  expect(opened()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
});
test("cancelling while the command is checked prevents a late launch and paste", async () => {
  let release!: () => void; inventoryGate = new Promise(resolve => { release = resolve; });
  await hotkeyResult("Open T3");
  expect(view().status).toBe("transcribing");
  button("Cancel").props.onClick(); await flush();
  release(); await settle();
  expect(opened()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(0);
});
test("API recordings never run commands", async () => {
  await loaded(); await control("start", "api", true); await emit("recording"); await control("stop"); await audio();
  const requestId = commands("transcribe")[0].args.command.requestId;
  await emit("result", {requestId,text:"Open T3"}, "speech");
  expect(inventories()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
});
test("duplicate results while a command is checked run it once", async () => {
  let release!: () => void; inventoryGate = new Promise(resolve => { release = resolve; });
  const requestId = await hotkeyResult("Open T3");
  await emit("result", {requestId,text:"Open T3"}, "speech");
  expect(inventories()).toHaveLength(1);
  release(); await settle();
  expect(opened()).toHaveLength(1);
  expect(commands("paste")).toHaveLength(0);
});
test("voice-command switch off preserves hotkey dictation", async () => {
  view().voiceCommands = false;
  await hotkeyResult("Open T3", "double");
  expect(inventories()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
});

test("ordinary dictation never runs a command, even for an app-opening phrase", async () => {
  await hotkeyResult("Open T3", "double");
  expect(inventories()).toHaveLength(0);
  expect(opened()).toHaveLength(0);
  expect(commands("paste")[0].args.command.text).toBe("Open T3");
});
test("command chord finishes capture without upgrading ordinary dictation", async () => {
  await loaded(); await emit("gesture", {gesture:"double"}); await emit("recording");
  await emit("gesture", {gesture:"command"}); await audio();
  await emit("result", {text:"Open T3",requestId:commands("transcribe")[0].args.command.requestId}, "speech");
  expect(inventories()).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
});
test("disabled command shortcut does not start a recording", async () => {
  await loaded(); view().voiceCommands = false; await emit("gesture", {gesture:"command"});
  expect(commands("record")).toHaveLength(0);
});

test("command chord can finish while microphone arms without changing mode", async () => {
  await loaded(); await emit("gesture", {gesture:"command"});
  await emit("gesture", {gesture:"command"});
  await emit("recording");
  expect(commands("stop")).toHaveLength(1);
  await audio();
  await emit("result", {text:"Open T3",requestId:commands("transcribe")[0].args.command.requestId}, "speech");
  expect(inventories()).toHaveLength(1);
});

test("one command opens a named app and positions its window before completion", async () => {
  const requestId = await hotkeyResult("Open T3 to the right"); await settle();
  expect(opened()).toHaveLength(1);
  expect(commands("positionNavigationWindow").find(c => c.args.command.layout === "right_half")?.args.command).toMatchObject({bundleId:"com.t3tools.t3code", displayId:"1"});
  expect(commands("positionNavigationWindow").every(c => c.args.command.requestId.startsWith(requestId))).toBe(true);
  expect(commands("paste")).toHaveLength(0);
});

for (const [action, phrase] of [["close_window", "Close T3"], ["quit_app", "Quit T3"], ["kill_app", "Kill T3"]]) {
  test(`${phrase} dispatches only its native lifecycle operation`, async () => {
    await hotkeyResult(phrase); await settle();
    expect(commands("manageNavigationApp")[0].args.command).toMatchObject({operation:action,bundleId:"com.t3tools.t3code"});
    expect(opened()).toHaveLength(0);
    expect(commands("positionNavigationWindow")).toHaveLength(0);
    expect(commands("paste")).toHaveLength(0);
    expect(view().status).toBe("ready");
  });
  test(`${phrase} with a pending save dialog never pastes or escalates`, async () => {
    navigationOutcome = {status:"partial",code:"close_pending",message:"Save dialog is open"};
    await hotkeyResult(phrase); await settle();
    expect(commands("manageNavigationApp")).toHaveLength(1);
    expect(commands("paste")).toHaveLength(0);
    expect(view().status).toBe("ready");
  });
}
test("spoken T3 variants and <app> <direction> run locally", async () => {
  await hotkeyResult("D three left."); await settle();
  expect(opened().map(c => c.args.appId)).toEqual(["com.t3tools.t3code"]);
  expect(commands("positionNavigationWindow").find(c => c.args.command.layout === "left_half")?.args.command).toMatchObject({bundleId:"com.t3tools.t3code", displayId:"1"});
  expect(commands("paste")).toHaveLength(0);
});
test("full screen maximizes the recording-start app without opening anything", async () => {
  await loaded(); await emit("gesture", {gesture:"command"});
  await emit("recording", {navigationContext:{appId:"com.t3tools.t3code", appName:"T3 Code", pointerDisplayId:"2"}});
  await emit("gesture", {gesture:"single"}); await audio();
  await emit("result", {text:"Full screen.", requestId:commands("transcribe")[0].args.command.requestId}, "speech"); await settle();
  expect(opened()).toHaveLength(0);
  expect(commands("positionNavigationWindow").map(c => c.args.command)).toMatchObject([{bundleId:"com.t3tools.t3code", layout:"maximize", displayId:"2"}]);
  expect(commands("paste")).toHaveLength(0);
});
test("a named display moves the window there and keeps its size", async () => {
  await hotkeyResult("T3 to the XDR"); await settle();
  expect(commands("positionNavigationWindow").find(c => c.args.command.displayId === "2")?.args.command).toMatchObject({bundleId:"com.t3tools.t3code", layout:"none"});
  expect(commands("paste")).toHaveLength(0);
});
test("Force quit T3 kills it through the lifecycle executor", async () => {
  await hotkeyResult("Force quit T3"); await settle();
  expect(commands("manageNavigationApp")[0].args.command).toMatchObject({operation:"kill_app",bundleId:"com.t3tools.t3code"});
  expect(commands("paste")).toHaveLength(0);
});
test("a spoken web address opens in the browser when it is the only candidate", async () => {
  urlCandidates = ["https://github.com/"];
  const requestId = await hotkeyResult("Open github dot com"); await settle();
  expect(calls.find(c => c.name === "url_candidates")?.args.text).toBe("Open github dot com");
  expect(commands("openNavigationURL")[0].args.command).toMatchObject({url:"https://github.com/", layout:"none"});
  expect(commands("openNavigationURL")[0].args.command.requestId.startsWith(requestId)).toBe(true);
  expect(commands("paste")).toHaveLength(0);
});
for (const [text, urls] of [["Open dutch laravel foundation dot nl", ["https://dutchlaravelfoundation.nl/", "https://foundation.nl/"]], ["T3 to the Dell", []], ["D three D left.", []]] as const) test(`"${text}" matches no local rule and is pasted`, async () => {
  urlCandidates = [...urls];
  await hotkeyResult(text); await settle();
  expect(commands("openNavigationURL")).toHaveLength(0);
  expect(commands("positionNavigationWindow")).toHaveLength(0);
  expect(commands("paste")[0].args.command.text).toBe(text);
});
test("cancelling lifecycle verification suppresses late completion and paste", async () => {
  navigationOutcome = null;
  await hotkeyResult("Quit T3"); await settle();
  const sent = commands("manageNavigationApp").at(-1)!.args.command;
  button("Cancel").props.onClick(); await flush();
  listeners.get("navigation-result")?.({payload:{requestId:sent.requestId,status:"partial",code:"pending",message:"Pending"}}); await flush();
  expect(commands("copy")).toHaveLength(0);
  expect(commands("paste")).toHaveLength(0);
  expect(view().message).toBe("Command cancelled");
});

test("compound command executes verified steps once without a planner call or paste", async () => {
  await hotkeyResult("Open T3 Code and open its browser");
  for (let i=0;i<10;i++) await flush();
  expect(calls.filter(c => c.name === "plan_routine")).toHaveLength(0);
  expect(calls.filter(c => c.name === "open_navigation_app")).toHaveLength(1);
  expect(commands("positionNavigationWindow")).toHaveLength(1);
  expect(commands("ensureAppControl")).toHaveLength(1);
  expect(commands("paste")).toHaveLength(0);
  expect(view().lastNavigation).toContain("completed");
});
test("failed compound command never pastes after an attempted action", async () => {
  navigationOutcome = {status:"failed",code:"missing",message:"Missing window"};
  await hotkeyResult("Open T3 Code and open its browser");
  for (let i=0;i<10;i++) await flush();
  expect(commands("ensureAppControl")).toHaveLength(0);
  expect(commands("paste")).toHaveLength(0);
  expect(view().lastNavigation).toContain("failed");
});
test("an unknown compound tail runs nothing and is pasted", async () => {
  await hotkeyResult("Open T3 Code and send a message");
  for (let i=0;i<10;i++) await flush();
  expect(calls.filter(c => c.name === "open_navigation_app")).toHaveLength(0);
  expect(commands("paste")).toHaveLength(1);
});


test("the online planner is never asked, even with an older build's stored setting",async()=>{
 storage.set("operator.routinePlanner","true");storage.set("operator.controlTrial","true");
 await hotkeyResult("Bring T3 forward and reveal its browser");for(let i=0;i<10;i++)await flush();
 expect(calls.filter(c=>c.name==="plan_routine")).toHaveLength(0);expect(commands("paste")).toHaveLength(1);
 button("Settings").props.onClick();
 expect(button("Plan multi-step commands online")).toBeUndefined();expect(button("App controls trial")).toBeUndefined();
});
test("completion API cannot turn an executing compound into dictation or disable Escape",async()=>{
 navigationOutcome=null;await hotkeyResult("Open T3 and open its browser");await flush();
 await control("stopAndWait","external");
 expect(calls.find(c=>c.name==="control_reply"&&c.args.id==="external")?.args.result.code).toBe(409);
 await emit("gesture",{gesture:"escape"});expect(view().message).toBe("Command cancelled");expect(commands("paste")).toHaveLength(0);
});

test("command transcription keeps Escape cancellable without unloading the speech model",async()=>{
 await loaded();storage.set("operator.voiceCommands","true");
 // The mounted preference is enabled through the same shortcut setup as hotkeyResult.
 await emit("gesture",{gesture:"command"});await emit("recording");await emit("gesture",{gesture:"single"});await audio();
 const job=commands("transcribe").at(-1)!.args.command.requestId;
 await emit("gesture",{gesture:"escape"});
 expect(view().status).toBe("ready");expect(view().loaded).toBe("cohere-transcribe");
 expect(calls.filter(c=>c.name==="restart")).toHaveLength(0);
 await emit("result",{requestId:job,model:"cohere-transcribe",text:"Open T3 and open its browser"},"speech");
 expect(calls.filter(c=>c.name==="open_navigation_app")).toHaveLength(0);expect(commands("paste")).toHaveLength(0);
 expect(commands("feedback").at(-1)?.args.command.state).toBe("cancelled");
});
test("routine indicator persists until Escape and late native success cannot continue",async()=>{
 navigationOutcome=null;
 await hotkeyResult("Open T3 and open its browser");await flush();
 expect(commands("feedback").at(-1)?.args.command.state).toBe("transcribing");
 const sent=commands("positionNavigationWindow").at(-1)!.args.command;
 await emit("gesture",{gesture:"escape"});
 listeners.get("navigation-result")?.({payload:{requestId:sent.requestId,status:"success",code:"app_focused",message:"late"}});
 await flush();
 expect(commands("ensureAppControl")).toHaveLength(0);expect(commands("paste")).toHaveLength(0);
 expect(commands("feedback").at(-1)?.args.command.state).toBe("cancelled");
 expect(view().message).toBe("Command cancelled");
});

test("completion request cannot downgrade command capture to dictation before Escape", async () => {
  await loaded(); await emit("gesture",{gesture:"command"}); await emit("recording");
  await control("stopAndWait","command-completion");
  expect(calls.find(c=>c.name==="control_reply" && c.args.id==="command-completion")?.args.result.code).toBe(409);
  await control("stop"); await audio();
  const requestId=commands("transcribe").at(-1)!.args.command.requestId;
  await emit("gesture",{gesture:"escape"});
  await emit("result",{requestId,text:"Open Chrome"},"speech");
  expect(commands("paste")).toHaveLength(0);
  expect(commands("copy")).toHaveLength(0);
});

test("Escape during pending command fallback cancels native paste and ignores late acknowledgement", async () => {
  const requestId = await hotkeyResult("Unsupported command");
  expect(commands("paste")).toHaveLength(1);
  expect(commands("feedback").at(-1)?.args.command.state).toBe("transcribing");
  await emit("gesture",{gesture:"escape"});
  expect(commands("cancelPaste").at(-1)?.args.command.requestId).toBe(requestId);
  expect(JSON.parse(storage.get("operator.commandHistory.v1")!).find((run:any)=>run.id===requestId).status).toBe("cancelled");
  expect(JSON.parse(storage.get("operator.runs")!).find((run:any)=>run.id===requestId).mode).toBe("routine");
  expect(view().message).toBe("Command cancelled");
  expect(commands("feedback").at(-1)?.args.command.state).toBe("cancelled");
  await emit("pasted",{requestId});
  expect(view().message).toBe("Command cancelled");
  expect(commands("copy")).toHaveLength(0);
});

test("menu history follows last recording mode including cancellation", async () => {
  await loaded();
  await emit("gesture",{gesture:"command"});
  expect(storage.get("operator.lastActivity")).toBe("routines");
  await emit("gesture",{gesture:"escape"});
  expect(storage.get("operator.lastActivity")).toBe("routines");
  await emit("cancelled");
  await emit("gesture",{gesture:"double"});
  expect(storage.get("operator.lastActivity")).toBe("transcriptions");
});

test("existing history selects last mode before preference has been created", async () => {
  const {lastActivity} = await import("../src/activity");
  storage.set("operator.commandHistory.v1",JSON.stringify([{id:"command",created:"2026-09-24T08:00:00Z",source:"voice"}]));
  storage.set("operator.runs",JSON.stringify([{id:"command",created:"2026-09-24T08:00:00Z"},{id:"dictation",created:"2026-09-24T07:00:00Z"}]));
  expect(lastActivity()).toBe("routines");
  storage.set("operator.runs",JSON.stringify([{id:"dictation",created:"2026-09-24T09:00:00Z"}]));
  expect(lastActivity()).toBe("transcriptions");
});


test("unique installed-name shorthand opens locally without model or paste",async()=>{
 await hotkeyResult("Open T3");
 expect(calls.filter(c=>c.name==="plan_routine")).toHaveLength(0);
 expect(calls.filter(c=>c.name==="routine_inventory")).toHaveLength(1);
 expect(calls.find(c=>c.name==="open_navigation_app")?.args.appId).toBe("com.t3tools.t3code");
 expect(commands("positionNavigationWindow")).toHaveLength(1);
 expect(commands("paste")).toHaveLength(0);
});
test("room switch runs Rooms locally without model or paste",async()=>{
 await hotkeyResult("Room DLF and open T3");
 expect(calls.filter(c=>c.name==="plan_routine")).toHaveLength(0);
 expect(calls.filter(c=>c.name==="switch_room").map(c=>c.args)).toEqual([{room:"dlf"}]);
 expect(calls.find(c=>c.name==="open_navigation_app")?.args.appId).toBe("com.t3tools.t3code");
 expect(calls.findIndex(c=>c.name==="switch_room")).toBeLessThan(calls.findIndex(c=>c.name==="open_navigation_app"));
 expect(commands("paste")).toHaveLength(0);
});
test("a bare known room name switches rooms locally",async()=>{
 await hotkeyResult("Orbit.");
 expect(calls.filter(c=>c.name==="switch_room").map(c=>c.args)).toEqual([{room:"orbit"}]);
 expect(commands("paste")).toHaveLength(0);
});
test("ordinary dictation never switches rooms",async()=>{
 await hotkeyResult("Room DLF", "double");
 expect(calls.filter(c=>c.name==="switch_room")).toHaveLength(0);
 expect(commands("paste")).toHaveLength(1);
});
test("ordinary dictation skips the local opening inventory",async()=>{
 await hotkeyResult("Open T3", "double");
 expect(calls.filter(c=>c.name==="routine_inventory")).toHaveLength(0);
 expect(calls.filter(c=>c.name==="open_navigation_app")).toHaveLength(0);
 expect(commands("paste")).toHaveLength(1);
});


test("bare app shorthand uses the same local activation path",async()=>{
 await hotkeyResult("T3");
 expect(calls.filter(c=>c.name==="plan_routine")).toHaveLength(0);
 expect(calls.find(c=>c.name==="open_navigation_app")?.args.appId).toBe("com.t3tools.t3code");
 expect(commands("paste")).toHaveLength(0);
});

test("commands and dictation both transcribe with Cohere Transcribe", async () => {
  await loaded();
  await emit("gesture", {gesture:"command"}); await emit("recording"); await emit("gesture", {gesture:"single"}); await audio();
  expect(commands("transcribe").at(-1)?.args.command.model).toBe("cohere-transcribe");
  await emit("gesture", {gesture:"escape"}); await emit("cancelled");
  await emit("gesture", {gesture:"double"}); await emit("recording"); await control("stop"); await audio();
  expect(commands("transcribe").at(-1)?.args.command.model).toBe("cohere-transcribe");
  expect(commands("unload")).toHaveLength(0);
});
test("a late command result after Escape cannot execute or paste", async () => {
  await loaded();
  await emit("gesture", {gesture:"command"}); await emit("recording"); await control("stop"); await audio();
  const requestId=commands("transcribe").at(-1)!.args.command.requestId;
  await emit("gesture", {gesture:"escape"});
  await emit("result", {requestId,model:"cohere-transcribe",text:"Open T3"}, "speech");
  expect(commands("paste")).toHaveLength(0);
  expect(calls.filter(c=>c.name==="open_navigation_app")).toHaveLength(0);
  expect(view().loaded).toBe("cohere-transcribe");
});

async function pauseRecording() {
  view().pauseTranscription = true;
  await loaded(); await control("start"); await emit("recording");
  return commands("record").at(-1)!.args.command.requestId;
}
const pause = (requestId: string) => emit("audioPause", {requestId, endSeconds:6, cutSample:90400});
test("Operator always transcribes during pauses and always pastes; a stored off is ignored", async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
  storage.set("operator.pauseTranscription", "false"); storage.set("operator.autoPaste", "false");
  App(); mounted = true; for (const effect of effects) effect(); await flush();
  expect(view().pauseTranscription).toBe(true);
  expect(view().autoPaste).toBe(true);
  button("Settings").props.onClick();
  expect(button("Transcribe during pauses")).toBeUndefined();
  expect(button("Paste after dictation")).toBeUndefined();
  await loaded(); await emit("gesture", {gesture:"double"}); await emit("recording");
  expect(commands("record").at(-1)?.args.command.pauseTranscription).toBe(true);
  await emit("gesture", {gesture:"single"}); await audio();
  await emit("result", {requestId: commands("transcribe")[0].args.command.requestId, model:"cohere-transcribe", text:"Pasted"}, "speech");
  expect(commands("paste")).toHaveLength(1);
});
test("Operator always uses Cohere Transcribe with Whisper detecting the language; older settings are ignored", async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
  storage.set("operator.speechModel", '"whisper-turbo"'); storage.set("operator.languageDetector", '"speechbrain"'); storage.set("operator.language", '"de"');
  storage.set("operator.termFix", "false"); storage.set("operator.postProcessing", '"s1-mini"'); storage.set("operator.beamSearch", "true");
  storage.set("operator.idleUnload", "true"); storage.set("operator.whisperAlternatives", "true");
  App(); mounted = true; for (const effect of effects) effect(); await flush();
  expect(view()).toMatchObject({selected:"cohere-transcribe", languageDetector:"whisper", language:"auto", termFix:true, postProcessing:"qwen35-4b", whisperAlternatives:false});
  expect(commands("load").at(-1)?.args.command).toEqual({action:"load", model:"cohere-transcribe", detector:"whisper", server:{enabled:false, addresses:"", token:""}});
  button("Settings").props.onClick();
  for (const label of ["Speech model", "Language detection", "Language", "Dictionary term fix", "Post-processing", "Use Whisper's alternatives", "Free memory when idle", "Keep local models loaded", "Better word choice", "Copy token", "Integrated browser URL"])
    expect(button(label)).toBeUndefined();
  await loaded(); await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  expect(job).toMatchObject({model:"cohere-transcribe", language:"auto", postProcessing:"qwen35-4b", termFix:true});
  expect(job.beamSize).toBeUndefined();
  expect(job.alternatives).toBeUndefined();
});
test("Stream text is off until turned on, then a pause shows the words and still waits to paste", async () => {
  expect(view().streamText).toBe(false);
  expect(view().liveText).toBe("");
  button("Settings").props.onClick();
  const toggle = button("Stream text");
  expect(toggle).toBeDefined();
  const id = await pauseRecording();
  await pause(id);
  expect(commands("preparePause")[0].args.command.stream).toBeUndefined();
  toggle.props.onChange({ target: { checked: true } });
  expect(view().streamText).toBe(true);
  expect(storage.get("operator.streamText")).toBe("true");
  await emit("pauseReady", { requestId: id, preparedSeconds: 5.65, segments: 1 }, "speech");
  await pause(id);
  expect(commands("preparePause").at(-1)?.args.command.stream).toBe(true);
  await emit("streamText", { requestId: id, text: "Hello from the pause" }, "speech");
  expect(view().liveText).toBe("Hello from the pause");
  expect(view().status).toBe("recording");
  expect(commands("paste")).toHaveLength(0);
  await emit("streamText", { requestId: "other", text: "Not this dictation" }, "speech");
  expect(view().liveText).toBe("Hello from the pause");
  await emit("gesture", { gesture: "escape" });
  await emit("gesture", { gesture: "double" }); await emit("recording");
  const pasted = commands("record").at(-1)!.args.command.requestId;
  await emit("audioPause", { requestId: pasted, endSeconds: 6, cutSample: 90400 });
  expect(commands("preparePause").at(-1)?.args.command.stream).toBe(true);
  await emit("streamText", { requestId: pasted, text: "Live phrase" }, "speech");
  expect(view().liveText).toBe("Live phrase");
  expect(commands("paste")).toHaveLength(0);
  await emit("gesture", { gesture: "single" }); await audio({ requestId: pasted });
  await emit("result", { requestId: pasted, model: "cohere-transcribe", text: "Live phrase and the rest" }, "speech");
  expect(commands("paste")).toHaveLength(1);
  expect(commands("paste")[0].args.command.text).toBe("Live phrase and the rest");
});
test("pause work is bounded and cannot finish, save or paste during capture", async () => {
  const id = await pauseRecording();
  expect(commands("record").at(-1)?.args.command.pauseTranscription).toBe(true);
  await pause(id); await pause(id);
  expect(commands("preparePause")).toHaveLength(1);
  // The native Silero cut reaches the worker unchanged.
  expect(commands("preparePause")[0].args.command).toMatchObject({requestId:id, endSeconds:6, cutSample:90400});
  // Operator: the hint that arrived meanwhile is sent once the first is ready (one in flight).
  await emit("pauseReady", {requestId:id, preparedSeconds:5.65, segments:1}, "speech");
  expect(commands("preparePause")).toHaveLength(2);
  expect(view().status).toBe("recording"); expect(view().runs).toHaveLength(0);
  expect(commands("paste")).toHaveLength(0);
  expect(commands("preparePause")[1].args.command.sentenceCut).toBeUndefined();
  // Only the newest waits, and a sentence gap never replaces a waiting Silero pause.
  await emit("audioPause", {requestId:id, endSeconds:7, cutSample:100000});
  await emit("audioPause", {requestId:id, endSeconds:7.5, cutSample:110000, sentenceCut:true});
  await emit("pauseReady", {requestId:id, preparedSeconds:5.65, segments:1}, "speech");
  expect(commands("preparePause")).toHaveLength(3);
  expect(commands("preparePause")[2].args.command).toMatchObject({cutSample:100000});
  expect(commands("preparePause")[2].args.command.sentenceCut).toBeUndefined();
  // Operator's sentence cut (operator-native's SentenceRule) is marked for the worker.
  await emit("pauseReady", {requestId:id, preparedSeconds:5.65, segments:1}, "speech");
  await emit("audioPause", {requestId:id, endSeconds:9.2, cutSample:145600, sentenceCut:true});
  expect(commands("preparePause")[3].args.command).toMatchObject({requestId:id, endSeconds:9.2, cutSample:145600, sentenceCut:true});
  await control("stopAndWait", "pause-completion"); await audio({speechEnd: 81920});
  expect(commands("transcribe").at(-1)?.args.command.pauseTranscription).toBe(true);
  expect(commands("transcribe").at(-1)?.args.command.speechEnd).toBe(81920);
  expect(calls.filter(c=>c.name==="control_reply" && c.args.id==="pause-completion")).toHaveLength(0);
  await emit("result", {requestId:id, model:"cohere-transcribe", text:"Full text"}, "speech");
  expect(commands("paste")).toHaveLength(1);
  await emit("pasted", {requestId:id});
  expect(calls.find(c=>c.name==="control_reply" && c.args.id==="pause-completion")?.args.result.code).toBe(200);
});
test("failed pause stays recording and final still transcribes", async () => {
  const id = await pauseRecording(); await pause(id);
  await emit("pauseReady", {requestId:id, message:"Snapshot unavailable"}, "speech");
  expect(view().status).toBe("recording"); expect(commands("cancel")).toHaveLength(0);
  await pause(id); expect(commands("preparePause")).toHaveLength(1);
  await control("stop"); await audio(); expect(commands("transcribe")).toHaveLength(1);
});
test("cancel then new recording rejects stale pause and native audio events", async () => {
  const old = await pauseRecording(); await pause(old);
  await emit("gesture", {gesture:"escape"});
  expect(commands("discardPauses")).toHaveLength(1);
  await control("start"); await emit("recording");
  const id = commands("record").at(-1)!.args.command.requestId;
  await emit("pauseReady", {requestId:old, preparedSeconds:5}, "speech");
  await emit("audio", {requestId:old, samples:16000, recorded:true});
  await emit("cancelled", {requestId:old}); await pause(old); await pause(id);
  expect(commands("transcribe")).toHaveLength(0);
  expect(commands("preparePause")).toHaveLength(2);
  expect(view().status).toBe("recording");
});
test("pauses respect off, command mode, cold model and stop", async () => {
  // Off only in Operator (Settings); the coordinator's off path stays.
  view().pauseTranscription = false;
  await loaded(); await control("start"); await emit("recording");
  await pause(commands("record").at(-1)!.args.command.requestId);
  expect(commands("preparePause")).toHaveLength(0);
  await emit("gesture", {gesture:"escape"});
  view().pauseTranscription=true;
  await emit("gesture", {gesture:"command"}); await emit("recording");
  expect(commands("record").at(-1)?.args.command.pauseTranscription).toBe(false);
  await pause(commands("record").at(-1)!.args.command.requestId);
  expect(commands("preparePause")).toHaveLength(0);
  await emit("gesture", {gesture:"escape"});
  view().loaded=undefined;
  await control("start"); await emit("recording");
  const id=commands("record").at(-1)!.args.command.requestId;
  await pause(id); expect(commands("preparePause")).toHaveLength(0);
  await loaded(); await control("stop"); await pause(id);
  expect(commands("preparePause")).toHaveLength(0);
});
test("late microphone start after cancellation is stopped without reviving the session", async () => {
  const id=await pauseRecording();
  await emit("gesture", {gesture:"escape"});
  await emit("recording", {requestId:id});
  expect(commands("cancel")).toHaveLength(2);
  expect(view().status).toBe("ready");
  await pause(id); expect(commands("preparePause")).toHaveLength(0);
});
test("the speech slot loads Whisper; a stored engine choice is ignored", async () => {
  expect(calls.some(c => c.name === "set_speech_engine")).toBe(false);
  expect(commands("load").map(c => c.args.engine)).toEqual(["speech"]);
  await loaded();
  button("Settings").props.onClick();
  expect(button("Speech engine")).toBeUndefined();
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  expect(commands("transcribe")[0].args.engine).toBe("speech");
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Hello there", seconds: 0.8, duration: 1, runtime: "swift" }, "speech");
  expect(view().runs[0].runtime).toBeUndefined();
  await emit("error", { message: "Inference failed" }, "speech");
  expect(view().error).toBe("Inference failed");
});
test("model download progress fills the status card's bar", async () => {
  expect(view().status).toBe("loading");
  await emit("progress", { message: "Loading the speech model…" }, "speech");
  expect(view().downloadProgress).toBeUndefined();
  await emit("progress", { message: "Downloading the speech model. This happens once.", bytes: 680e6, totalBytes: 1.6e9, percent: 42.5 }, "speech");
  expect(view().downloadProgress).toBe(0.425);
  expect(view().message).toBe("Downloading the speech model. This happens once.");
  await loaded();
  expect(view().downloadProgress).toBeUndefined();
  expect(view().status).toBe("ready");
});
// ---- Recordings in memory (no audio on disk) ----
test("a recording is transcribed from memory and released after its result", async () => {
  await loaded(); await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  expect(commands("transcribe")[0].args.engine).toBe("speech");
  expect(job.samples).toBe(16000);
  expect(job.path).toBeUndefined();
  expect(releases()).toEqual([]);
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Hello" }, "speech");
  expect(releases()).toEqual([job.requestId]);
  expect(view().runs[0].audioPath).toBeUndefined();
  expect(JSON.stringify(view().runs[0])).not.toContain("path");
});
test("an error releases the recording", async () => {
  await loaded(); await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  await emit("error", { requestId: job.requestId, message: "The recording did not reach the speech engine." }, "speech");
  expect(releases()).toEqual([job.requestId]);
  expect(view().error).toBe("The recording did not reach the speech engine.");
});
test("cancelling a recording lets operator-native free it; cancelling a transcription releases it", async () => {
  await loaded(); await control("start"); await emit("recording");
  button("Cancel").props.onClick(); await flush();
  expect(commands("cancel")).toHaveLength(1);
  expect(releases()).toEqual([]);
  await emit("cancelled");
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  button("Cancel").props.onClick(); await flush();
  expect(releases()).toEqual([job.requestId]);
  expect(calls.filter(c => c.name === "restart").map(c => c.args.engine)).toEqual(["speech"]);
  // A late result for the cancelled recording does nothing.
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Late" }, "speech");
  expect(view().runs).toHaveLength(0);
});
test("stop during arming transcribes the recording once the microphone opened", async () => {
  await loaded(); await control("start");
  expect(view().status).toBe("arming");
  await control("stop");
  expect(commands("stop")).toHaveLength(0);
  await emit("recording");
  expect(commands("stop")).toHaveLength(1);
  await audio();
  expect(commands("transcribe")[0].args.command.samples).toBe(16000);
});
test("a recording that ends before the model loads waits in memory, then transcribes", async () => {
  await control("start"); await emit("recording"); await control("stop"); await audio();
  expect(commands("transcribe")).toHaveLength(0);
  expect(view().status).toBe("transcribing");
  const status = () => calls.filter(c => c.name === "publish_status").at(-1)?.args.snapshot;
  expect(releases()).toEqual([]);
  await loaded();
  const job = commands("transcribe")[0].args.command;
  expect(job.samples).toBe(16000);
  expect(job.requestId).toBe(commands("record")[0].args.command.requestId);
  expect(status()).toBeDefined();
});
test("speech worker exit during a recording restarts it; the recording continues and transcribes", async () => {
  await loaded(); await control("start"); await emit("recording");
  const id = commands("record")[0].args.command.requestId;
  await emit("exited", {}, "speech");
  expect(commands("cancel")).toHaveLength(0);
  expect(view().status).toBe("recording");
  expect(view().loaded).toBeUndefined();
  expect(commands("load")).toHaveLength(2);
  await loaded();
  expect(view().status).toBe("recording");
  await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  expect(job.requestId).toBe(id);
  expect(job.samples).toBe(16000);
  await emit("result", { requestId: id, model: "cohere-transcribe", text: "Survived" }, "speech");
  expect(view().runs[0].text).toBe("Survived");
  expect(releases()).toEqual([id]);
});
test("speech worker exit during transcription sends the recording again", async () => {
  await loaded(); await control("start"); await emit("recording"); await control("stopAndWait", "crash"); await audio();
  const first = commands("transcribe")[0].args.command;
  await emit("exited", {}, "speech");
  expect(view().status).toBe("transcribing");
  expect(releases()).toEqual([]);
  expect(commands("load")).toHaveLength(2);
  expect(commands("transcribe")).toHaveLength(1);
  await loaded();
  const second = commands("transcribe")[1].args.command;
  expect(second.requestId).toBe(first.requestId);
  expect(second.samples).toBe(first.samples);
  // After three restarts the next exit fails it.
  for (let i = 0; i < 2; i++) { await emit("exited", { restarting: true }, "speech"); await loaded(); }
  expect(releases()).toEqual([]);
  await emit("exited", { restarting: true }, "speech");
  expect(view().status).toBe("loading");
  expect(view().error).toContain("speech engine kept stopping");
  expect(releases()).toEqual([first.requestId]);
  expect(calls.find(c => c.name === "control_reply" && c.args.id === "crash")?.args.result.code).toBe(500);
});

// Post-processing (model cleanup of dictation).
const cleanupCommands = () => calls.filter(c => c.name === "send" && ["loadCleanup", "unloadCleanup"].includes(c.args.command.action)).map(c => [c.args.command.action, c.args.command.model]);
test("post-processing is always Qwen3.5 4B: it loads after the speech model; no setting", async () => {
  expect(view().postProcessing).toBe("qwen35-4b");
  expect(calls.find(c => c.name === "publish_status")?.args.snapshot.postProcessing).toMatchObject({model:"qwen35-4b", state:"loading"});
  expect(commands("load")).toHaveLength(1);
  expect(cleanupCommands()).toEqual([["loadCleanup", "qwen35-4b"]]);
  await loaded();
  await emit("cleanupProgress", {model:"qwen35-4b", percent:42.5, bytes:1, totalBytes:2}, "speech");
  expect(view().cleanupState).toMatchObject({state:"downloading", percent:42.5});
  await emit("cleanupLoaded", {model:"qwen35-4b", seconds:1.2}, "speech");
  expect(view().cleanupState).toEqual({model:"qwen35-4b", state:"ready"});
  button("Settings").props.onClick();
  expect(button("Post-processing")).toBeUndefined();
});
test("dictation asks for post-processing and keeps the original; commands never do", async () => {
  view().postProcessing = "qwen35-4b";
  await loaded();
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  expect(job.postProcessing).toBe("qwen35-4b");
  await emit("result", {requestId: job.requestId, model:"cohere-transcribe", text:"So I think it works.", cleanup:{model:"qwen35-4b", status:"cleaned", original:"so um I think it works", parts:{cleaned:1}}}, "speech");
  expect(view().runs[0].text).toBe("So I think it works.");
  expect(view().runs[0].cleanup).toEqual({model:"qwen35-4b", status:"cleaned", original:"so um I think it works"});
  expect(JSON.parse(storage.get("operator.runs")!)[0].cleanup.original).toBe("so um I think it works");
  expect(view().cleanupCounts).toEqual({cleaned:1, keptOriginal:0, timedOut:0, unchanged:0, alternativesOffered:0, alternativesApplied:0});
  // The guard kept the transcript: no original stored, counted as kept.
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const second = commands("transcribe")[1].args.command;
  await emit("result", {requestId: second.requestId, model:"cohere-transcribe", text:"Got it", cleanup:{model:"qwen35-4b", status:"kept", reasons:["rewrite"], seconds:0.31, stopSeconds:0.05}}, "speech");
  // The run records the outcome and the model's time, without an original.
  expect(view().runs[0].cleanup).toEqual({model:"qwen35-4b", status:"kept", seconds:0.31, stopSeconds:0.05});
  expect(view().cleanupCounts).toMatchObject({cleaned:1, keptOriginal:1});
  await emit("gesture", {gesture:"command"}); await emit("recording"); await control("stop"); await audio();
  expect(commands("transcribe")[2].args.command.postProcessing).toBeUndefined();
});
// Operator: Settings → Speech model, the Dictionary term fix, S1-mini.
test("Cohere Transcribe loads with Whisper as detector; pause parts and the stop name it", async () => {
  expect(view().selected).toBe("cohere-transcribe");
  expect(commands("load").at(-1)?.args.command).toEqual({action:"load", model:"cohere-transcribe", detector:"whisper", server:{enabled:false, addresses:"", token:""}});
  await loaded();
  expect(view().loaded).toBe("cohere-transcribe");
  const id = await pauseRecording(); await pause(id);
  expect(commands("preparePause").at(-1)?.args.command.model).toBe("cohere-transcribe");
  await control("stop"); await audio();
  expect(commands("transcribe").at(-1)?.args.command.model).toBe("cohere-transcribe");
  await emit("result", {requestId: id, model:"cohere-transcribe", text:"Laravel tests", termFix:[{heard:"Larival", term:"Laravel"}]}, "speech");
  expect(view().runs[0].model).toBe("cohere-transcribe");
  expect(view().runs[0].termFix).toEqual([{heard:"Larival", term:"Laravel"}]);
  // A load that finished with another detector loads again with Whisper.
  const before = commands("load").length;
  await emit("loaded", { model: "cohere-transcribe", seconds: 0.2, detector: "speechbrain" }, "speech");
  expect(commands("load").length).toBe(before + 1);
  expect(commands("load").at(-1)?.args.command.detector).toBe("whisper");
});
test("every recording asks the worker to route it; results keep the route; the line names model, language and detector", async () => {
  await loaded();
  await control("start"); await emit("recording");
  const routing = commands("prepareSpeech").at(-1)!.args.command;
  expect(routing.language).toBe("auto");
  await control("stop"); await audio();
  const job = commands("transcribe").at(-1)!.args.command;
  expect(job.model).toBe("cohere-transcribe");
  expect(job.requestId).toBe(routing.requestId);
  const attempt = {source:"live", speechSeconds:1.1, audioSeconds:1.6, language:"nl", probability:0.96, second:"en", raw:"br", rawProbability:0.6, mass:0.3, detectSeconds:0.01, detector:"speechbrain"} as const;
  const route = {model:"cohere-transcribe", language:"nl", source:"live", detector:"speechbrain", detected:"nl", probability:0.96, raw:"br", rawProbability:0.6, mass:0.3, speechSeconds:1.1, detectSeconds:0.01, attempts:[attempt]} as const;
  await emit("result", {requestId: job.requestId, model:"cohere-transcribe", language:"nl", text:"Dat werkt", route}, "speech");
  expect(view().runs[0]).toMatchObject({model:"cohere-transcribe", language:"nl", route});
  // /status publishes it as lastRoute (the mocked effects run only at mount).
  expect(view().lastRoute).toEqual(route);
  const run = view().runs[0];
  expect(routeLine(run)).toBe("Cohere Transcribe · Dutch · detected by SpeechBrain (96% of Cohere Transcribe's languages, live; raw: Breton 60%, in-list 30%)");
  expect(routeLine({...run, route:{...route, source:"stop", attempts:[attempt, {...attempt, source:"stop"}]}}))
    .toBe("Cohere Transcribe · Dutch · detected by SpeechBrain (96% of Cohere Transcribe's languages, at the stop, 2 tries; raw: Breton 60%, in-list 30%)");
  expect(routeLine({...run, route:{model:"whisper-turbo", language:"sv", source:"stop", detector:"whisper", detected:"sv", probability:0.97, raw:"sv", rawProbability:0.97, mass:1}}))
    .toBe("Whisper large-v3 Turbo · Swedish · detected by Whisper Turbo (97% of Whisper large-v3 Turbo's languages, at the stop; raw: Swedish 97%, in-list 100%)");
  expect(routeLine({...run, route:{model:"cohere-transcribe", language:"de", source:"fixed"}})).toBe("Cohere Transcribe · German · set in Settings");
  expect(routeLine({...run, route:{model:"cohere-transcribe", language:"auto", source:"stop", detector:"speechbrain"}})).toBe("Cohere Transcribe · no speech to detect");
  // Runs detected by the removed AmberNet keep its name.
  expect(routeLine({...run, route:{...route, detector:"ambernet"}}))
    .toBe("Cohere Transcribe · Dutch · detected by AmberNet (96% of Cohere Transcribe's languages, live; raw: Breton 60%, in-list 30%)");
  expect(routeLine({...run, route:{...route, source:"previous", detector:"ambernet"}})).toContain("(AmberNet unsure: Dutch 96%");
  // In doubt: the previous dictation's language, else English (no earlier dictation).
  expect(routeLine({...run, route:{...route, language:"en", source:"default", detector:"whisper", detected:"nl", probability:0.6}}))
    .toBe("Cohere Transcribe · English · English (no earlier dictation; Whisper Turbo unsure: Dutch 60%; raw: Breton 60%, in-list 30%)");
  expect(routeLine({...run, route:{model:"cohere-transcribe", language:"de", source:"previous", detector:"whisper"}}))
    .toBe("Cohere Transcribe · German · previous dictation's language (Whisper Turbo heard no language)");
  // Runs from the former Automatic model.
  expect(routeLine({...run, route:{mode:"automatic", model:"cohere-transcribe", language:"en", source:"stop"}})).toBe("Automatic (old): Cohere Transcribe, English");
  expect(modelSize("cohere-transcribe")).toBe("2.4 GB");
});
test("the Dictionary term fix is always on for dictation, never for commands", async () => {
  await loaded();
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const first = commands("transcribe").at(-1)!.args.command;
  expect(first.termFix).toBe(true);
  await emit("result", {requestId: first.requestId, model:"cohere-transcribe", text:"Hello"}, "speech");
  await emit("gesture", {gesture:"command"}); await emit("recording"); await control("stop"); await audio();
  expect(commands("transcribe").length).toBe(2);
  expect(commands("transcribe").at(-1)?.args.command.termFix).toBeUndefined();
});
test("pause parts ask for the same post-processing", async () => {
  view().postProcessing = "qwen35-4b";
  view().whisperAlternatives = true;
  const id = await pauseRecording(); await pause(id);
  expect(commands("preparePause")[0].args.command.postProcessing).toBe("qwen35-4b");
  expect(commands("preparePause")[0].args.command.alternatives).toBe(true);
  await control("stop"); await audio();
  expect(commands("transcribe")[0].args.command.postProcessing).toBe("qwen35-4b");
  expect(commands("transcribe")[0].args.command.alternatives).toBe(true);
});
test("post-processing prefills the reference during the recording; commands, None and cancels are handled", async () => {
  const prepares = () => commands("prepareCleanup").map(c => c.args.command);
  view().dictionary = "Qwen\nTauri"; view().dictionaryEnabled = true;
  // None only in Operator (Settings); the coordinator's None path stays.
  view().postProcessing = "none";
  await loaded();
  // None: nothing to prepare.
  await control("start"); await emit("recording"); await control("stop"); await audio();
  expect(prepares()).toHaveLength(0);
  await emit("result", {requestId: commands("transcribe")[0].args.command.requestId, model:"cohere-transcribe", text:"Plain"}, "speech");
  view().postProcessing = "qwen35-4b";
  await control("start"); await emit("recording");
  const id = commands("record").at(-1)!.args.command.requestId;
  expect(prepares()).toEqual([{action:"prepareCleanup", requestId:id, postProcessing:"qwen35-4b", language:"auto", dictionary:["Qwen", "Tauri"], context:""}]);
  // The screen context arrives during the recording: prepared again with it; a stale one is ignored.
  await emit("screenContextReady", {requestId:"old", context:"Other"});
  await emit("screenContextReady", {requestId:id, context:"Orbit Forksmith", contextSource:"Screenshot OCR"});
  expect(prepares()).toHaveLength(2);
  expect(prepares()[1]).toMatchObject({requestId:id, context:"Orbit Forksmith", dictionary:["Qwen", "Tauri"]});
  // Escape: the worker drops the prepared line.
  await emit("gesture", {gesture:"escape"});
  expect(commands("discardPauses").at(-1)?.args.command.requestId).toBe(id);
  // Commands never use post-processing.
  await emit("gesture", {gesture:"command"}); await emit("recording");
  expect(prepares()).toHaveLength(2);
  await emit("gesture", {gesture:"escape"});
  // Context after the stop changes nothing.
  await control("start"); await emit("recording"); await control("stop");
  const last = commands("record").at(-1)!.args.command.requestId;
  await emit("screenContextReady", {requestId:last, context:"Late"});
  expect(prepares().map(p => p.requestId)).toEqual([id, id, last]);
});
test("a restarted speech worker loads the cleanup model again", async () => {
  await loaded(); await control("start"); await emit("recording");
  expect(cleanupCommands()).toEqual([["loadCleanup", "qwen35-4b"]]);
  await emit("exited", {}, "speech");
  expect(commands("load")).toHaveLength(2);
  expect(cleanupCommands()).toEqual([["loadCleanup", "qwen35-4b"], ["loadCleanup", "qwen35-4b"]]);
});
test("a stored retired model (Qwen3.5 2B, Qwen3 4B) means Qwen3.5 4B", async () => {
  for (const stored of ["qwen-2b", "qwen-4b"]) {
    hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
    storage.set("operator.postProcessing", JSON.stringify(stored));
    App(); mounted = true;
    for (const effect of effects) effect();
    await flush();
    expect(view().postProcessing).toBe("qwen35-4b");
    await loaded();
    expect(cleanupCommands()).toEqual([["loadCleanup", "qwen35-4b"]]);
  }
});
test("the time tooltip names the cleanup model and shows the original", async () => {
  const { TranscriptList } = await import("../src/TranscriptList");
  const run = {id:"r", model:"whisper-turbo", text:"So I think it works.", seconds:0.4, duration:2, language:"en", created:new Date().toISOString(), cleanup:{model:"qwen35-4b", original:"so um I think it works"}};
  const find = (node: any): any => node && typeof node === "object" ? (node.type === "time" ? node : [node.props?.children].flat(Infinity).map(find).find(Boolean)) : undefined;
  const title = find(TranscriptList({runs:[run], copy(){}}))?.props.title;
  expect(title).toContain("Cleaned up (Qwen3.5 4B)");
  expect(title).toContain("Original: so um I think it works");
  const { cleanupLines } = await import("../src/postProcessing");
  // Every outcome shows the model's time, and the part after the stop.
  expect(cleanupLines({model:"qwen35-4b", status:"cleaned", seconds:0.321, stopSeconds:0.05, original:"so um"}))
    .toEqual(["Cleaned up (Qwen3.5 4B) · 0.32 s, 0.05 s after stop", "Original: so um"]);
  expect(cleanupLines({model:"qwen35-4b", status:"unchanged", seconds:0.2, stopSeconds:0.2})).toEqual(["Checked by Qwen3.5 4B, no changes · 0.20 s after stop"]);
  expect(cleanupLines({model:"qwen35-4b", status:"kept", seconds:0.9, stopSeconds:0.1})).toEqual(["Original kept (Qwen3.5 4B changed too much) · 0.90 s, 0.10 s after stop"]);
  expect(cleanupLines({model:"qwen35-4b", status:"timeout", seconds:1.5, stopSeconds:1.5})).toEqual(["Qwen3.5 4B timed out · 1.50 s after stop"]);
  // Whisper's alternatives the text uses.
  expect(cleanupLines({model:"qwen35-4b", status:"cleaned", seconds:0.3, stopSeconds:0.3, original:"a simple cute listener", alternatives:[{heard:"cute", chosen:"queue"}, {heard:"Nyx", chosen:"Nick's"}]}))
    .toEqual(["Cleaned up (Qwen3.5 4B) · 0.30 s after stop", "Whisper's alternative: queue (Whisper: cute), Nick's (Whisper: Nyx)", "Original: a simple cute listener"]);
  // Runs stored before timings: model and original only. Retired models keep their names.
  expect(cleanupLines({model:"qwen-2b", original:"so um"})).toEqual(["Cleaned up (Qwen3.5 2B)", "Original: so um"]);
  expect(cleanupLines({model:"qwen-4b", status:"unchanged"})).toEqual(["Checked by Qwen3 4B Instruct, no changes"]);
  // Operator: the stop's shorter limit. Earlier parts stay cleaned; the tooltip says the last part was not.
  const { runCleanup } = await import("../src/postProcessing");
  const timedOut = runCleanup({model:"qwen35-4b", status:"timeout", original:"Use Quen. Still waiting.",
    edits:[{from:"Quen", to:"Qwen"}], alternatives:{offered:[], applied:[{heard:"Quen", chosen:"Qwen"}]}});
  expect(timedOut?.original).toBe("Use Quen. Still waiting.");
  expect(timedOut?.edits).toEqual([{from:"Quen", to:"Qwen"}]);
  expect(cleanupLines(timedOut!)).toEqual(["Qwen3.5 4B timed out", "Whisper's alternative: Qwen (Whisper: Quen)", "Qwen: Quen → Qwen", "Original: Use Quen. Still waiting."]);
  const stored = runCleanup({model:"qwen35-4b", status:"cleaned", seconds:0.9, stopSeconds:0.52, original:"a b", stopStatus:"timeout"});
  expect(stored?.stopStatus).toBe("timeout");
  expect(cleanupLines(stored!)).toEqual(["Cleaned up (Qwen3.5 4B) · 0.90 s, 0.52 s after stop", "Last part not cleaned (Qwen3.5 4B took too long after the stop)", "Original: a b"]);
  expect(cleanupLines({model:"qwen35-4b", status:"timeout", seconds:0.51, stopSeconds:0.51, stopStatus:"timeout"})).toEqual(["Qwen3.5 4B timed out · 0.51 s after stop"]);
  // Operator: the model's edits are stored with the run and listed in the tooltip.
  const edited = runCleanup({model:"qwen35-4b", status:"cleaned", seconds:0.3, stopSeconds:0.1, original:"Use gwen in orbit.",
    edits:[{from:"gwen", to:"Qwen", scope:"global"}, {from:"orbit", to:"Orbit", scope:"global"}, {from:"bad"} as any]});
  expect(edited?.edits).toEqual([{from:"gwen", to:"Qwen", scope:"global"}, {from:"orbit", to:"Orbit", scope:"global"}]);
  expect(edited?.original).toBe("Use gwen in orbit.");
  expect(cleanupLines(edited!)).toEqual(["Cleaned up (Qwen3.5 4B) · 0.30 s, 0.10 s after stop", "Qwen: gwen → Qwen, orbit → Orbit", "Original: Use gwen in orbit."]);
  expect(runCleanup({model:"qwen35-4b", status:"unchanged", edits:[{from:"a", to:"b"}]})?.edits).toBeUndefined();
  const listed = find(TranscriptList({runs:[{...run, text:"Use Qwen in Orbit.", cleanup:edited!}], copy(){}}))?.props.title;
  expect(listed).toContain("Qwen: gwen → Qwen, orbit → Orbit");
  // Operator: Qwen's Dictionary decisions, replaced and kept, are stored and listed, also when nothing changed.
  const decided = runCleanup({model:"qwen35-4b", status:"cleaned", seconds:0.2, stopSeconds:0, original:"Ask Gwen. D3 code runs.",
    edits:[{from:"D3 code", to:"T3 Code", scope:"global"}], decisions:[{heard:"Gwen"}, {heard:"D3 code", chosen:"T3 Code"}, {chosen:"x"} as any]});
  expect(decided?.decisions).toEqual([{heard:"Gwen"}, {heard:"D3 code", chosen:"T3 Code"}]);
  expect(cleanupLines(decided!)).toEqual(["Cleaned up (Qwen3.5 4B) · 0.20 s, 0.00 s after stop", "Qwen: kept Gwen, D3 code → T3 Code", "Original: Ask Gwen. D3 code runs."]);
  const keptOnly = runCleanup({model:"qwen35-4b", status:"unchanged", seconds:0.15, stopSeconds:0.15, decisions:[{heard:"orbit"}]});
  expect(cleanupLines(keptOnly!)).toEqual(["Checked by Qwen3.5 4B, no changes · 0.15 s after stop", "Qwen: kept orbit"]);
});
test("Operator's dictation shortcut starts at right Option and can be recorded", async () => {
  expect(view().shortcut).toBe("double:rightOption");
  expect(calls.find(c => c.name === "set_shortcut")?.args.shortcut).toBe("double:rightOption");
  button("Settings").props.onClick();
  expect(button("Dictation shortcut").props.children).toBe("right ⌥");
  expect(button("Start dictation by")).toBeDefined();
  // Recording: Rust's event tap captures the next keys and sends them as shortcut-recorded.
  await button("Dictation shortcut").props.onClick(); await flush();
  expect(calls.find(c => c.name === "record_shortcut")?.args).toEqual({active:true});
  expect(button("Dictation shortcut").props.children).toBe("Press keys…");
  listeners.get("shortcut-recorded")!({payload:{shortcut:"press:control+option+key49"}}); await flush();
  expect(calls.filter(c => c.name === "set_shortcut").at(-1)?.args.shortcut).toBe("press:control+option+key49");
  expect(view().shortcut).toBe("press:control+option+key49");
  expect(storage.get("operator.shortcut")).toBe('"press:control+option+key49"');
  expect(button("Dictation shortcut").props.children).toBe("⌃⌥Space");
  // Press or hold; a combination never double-taps.
  const modes = () => [button("Start dictation by").props.children].flat(Infinity).map((o: any) => o.props.value);
  expect(modes()).toEqual(["press", "hold"]);
  button("Start dictation by").props.onChange({target:{value:"hold"}}); await flush();
  expect(view().shortcut).toBe("hold:control+option+key49");
  // A modifier recorded while holding stays a hold; its modes are double-tap and hold.
  await button("Dictation shortcut").props.onClick(); await flush();
  listeners.get("shortcut-recorded")!({payload:{shortcut:"double:leftOption"}}); await flush();
  expect(view().shortcut).toBe("hold:leftOption");
  expect(button("Dictation shortcut").props.children).toBe("left ⌥");
  expect(modes()).toEqual(["double", "hold"]);
  // Holding right ⌘ is allowed and disables the command chord for that shortcut.
  await button("Dictation shortcut").props.onClick(); await flush();
  listeners.get("shortcut-recorded")!({payload:{shortcut:"double:rightCommand"}}); await flush();
  expect(view().shortcut).toBe("hold:rightCommand");
  button("Start dictation by").props.onChange({target:{value:"hold"}}); await flush();
  expect(view().shortcut).toBe("hold:rightCommand");
  expect(button("Dictation shortcut")).toBeDefined();
  // The event tap's refusals are shown; nothing changes.
  await button("Dictation shortcut").props.onClick(); await flush();
  listeners.get("shortcut-recorded")!({payload:{error:"Add a modifier such as ⌃, ⌥ or ⌘"}}); await flush();
  expect(view().shortcut).toBe("hold:rightCommand");
  // Off.
  button("Turn off dictation shortcut").props.onClick(); await flush();
  expect(view().shortcut).toBe("off");
});
test("stored shortcuts: legacy names convert, valid keys stay and nonsense means off", async () => {
  const { shortcutSetting, shortcutParts } = await import("../src/shortcut");
  expect(shortcutSetting("holdLeftOption")).toBe("hold:leftOption");
  expect(shortcutSetting("fn")).toBe("double:fn");
  expect(shortcutSetting("rightOption")).toBe("double:rightOption");
  expect(shortcutSetting("hold:rightCommand")).toBe("hold:rightCommand");
  expect(shortcutSetting("press:key0")).toBe("off");
  expect(shortcutSetting("press:key96")).toBe("press:key96");
  expect(shortcutSetting("press:option+control+key2")).toBe("press:option+control+key2");
  expect(shortcutSetting("double:control+key2")).toBe("off");
  expect(shortcutSetting(42)).toBe("off");
  expect(shortcutParts("press:key96")).toEqual({start:"Press", key:"F5", finish:"Press it again to finish."});
  expect(shortcutParts("hold:control+option+shift+command+key49")?.key).toBe("⌃⌥⇧⌘Space");
});
test("a recorded combination's toggle starts and finishes dictation", async () => {
  await loaded();
  await emit("gesture", {gesture:"toggle"});
  expect(commands("record")).toHaveLength(1);
  await emit("recording");
  await emit("gesture", {gesture:"toggle"});
  expect(commands("stop")).toHaveLength(1);
  expect(view().status).toBe("transcribing");
});
test("a paste that did not land is marked Not pasted and stays on the clipboard", async () => {
  await loaded(); await control("start", "start", true); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  await emit("result", {requestId: job.requestId, model:"cohere-transcribe", text:"Hello"}, "speech");
  await emit("pasted", {requestId: job.requestId});
  expect(view().runs[0].delivery).toBe("pasted");
  await emit("pasteFailed", {requestId: job.requestId, message:"The paste did not reach a text field. Transcript copied to your clipboard."});
  expect(view().runs[0].delivery).toBe("not_pasted");
  expect(view().message).toContain("did not reach a text field");
  expect(JSON.parse(storage.get("operator.runs")!)[0].delivery).toBe("not_pasted");
});

// Supervision (src-tauri/src/supervisor.rs): Rust restarts helpers; React reloads and recovers.
test("an idle speech worker that stops is restarted and its model reloaded", async () => {
  await loaded();
  await emit("exited", { restarting: true }, "speech");
  expect(view().status).toBe("loading");
  expect(view().loaded).toBeUndefined();
  expect(commands("load")).toHaveLength(1);
  await emit("restarted", {}, "speech");
  expect(commands("load")).toHaveLength(2);
  await loaded();
  expect(view().status).toBe("ready");
  expect(view().error).toBe("");
});
test("after the supervisor gives up, Retry starts the helper again", async () => {
  await loaded();
  await emit("exited", { restarting: false }, "speech");
  await emit("workerFailed", { message: "The speech engine stopped 4 times within a minute. Click Retry to start it again." }, "speech");
  expect(view().status).toBe("idle");
  expect(view().error).toContain("4 times");
  button("Retry").props.onClick(); await flush();
  expect(calls.find(c => c.name === "retry_worker")?.args.engine).toBe("speech");
  expect(view().workerFailed).toBeUndefined();
  await emit("restarted", {}, "speech");
  expect(commands("load")).toHaveLength(2);
});
test("operator-native stopping during a recording fails it cleanly, with no stuck state", async () => {
  await loaded(); await control("start"); await emit("recording"); await control("stopAndWait", "lost");
  await emit("exited", { restarting: true }, "native");
  expect(view().status).toBe("ready");
  expect(view().error).toContain("recording was lost");
  expect(calls.find(c => c.name === "control_reply" && c.args.id === "lost")?.args.result.code).toBe(500);
  // Late audio from the old helper cannot start a transcription.
  await audio();
  expect(commands("transcribe")).toHaveLength(0);
  // The next recording works once the helper is back.
  await emit("restarted", {}, "native"); await emit("online", {}, "native");
  await control("start");
  expect(commands("record")).toHaveLength(2);
});
test("operator-native stopping during a transcription lets it finish; a lost paste is not stuck", async () => {
  await loaded(); await control("start", "start", true); await emit("recording"); await control("stop"); await audio();
  const job = commands("transcribe")[0].args.command;
  await emit("exited", { restarting: true }, "native");
  expect(view().status).toBe("transcribing");
  await emit("result", { requestId: job.requestId, model: "cohere-transcribe", text: "Still here" }, "speech");
  expect(commands("paste")).toHaveLength(1);
  await emit("exited", { restarting: true }, "native");
  expect(view().status).toBe("ready");
  expect(view().runs[0].text).toBe("Still here");
});
test("Return finishes a dictation and asks for Return after the paste; commands and idle ignore it", async () => {
  await loaded();
  await emit("gesture", {gesture:"submit"});
  expect(commands("record")).toHaveLength(0);
  await emit("gesture", {gesture:"double"}); await emit("recording");
  await emit("gesture", {gesture:"submit"});
  expect(commands("stop")).toHaveLength(1);
  await audio();
  const job = commands("transcribe")[0].args.command;
  await emit("result", {requestId: job.requestId, model:"cohere-transcribe", text:"Ship it"}, "speech");
  expect(commands("paste").at(-1)?.args.command).toMatchObject({text:"Ship it", requestId: job.requestId, submit:true});
  await emit("pasted", {requestId: job.requestId});
  // A plain finish pastes without Return.
  await emit("gesture", {gesture:"double"}); await emit("recording"); await emit("gesture", {gesture:"single"}); await audio();
  const plain = commands("transcribe")[1].args.command;
  await emit("result", {requestId: plain.requestId, model:"cohere-transcribe", text:"Draft"}, "speech");
  expect(commands("paste").at(-1)?.args.command.submit).toBeUndefined();
  await emit("pasted", {requestId: plain.requestId});
  // A command finished with Return is just finished.
  await emit("gesture", {gesture:"command"}); await emit("recording"); await emit("gesture", {gesture:"submit"});
  expect(commands("stop")).toHaveLength(3);
});

// Operator: Settings → Operator server (src/server.ts, whisper/…/Server/ServerClient.swift).
test("Operator server settings reach the worker with load and at once; results say where the models ran", async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
  storage.set("operator.server", JSON.stringify({enabled:true, addresses:"gpuhost:12330", token:" abc "}));
  App(); mounted = true; for (const effect of effects) effect(); await flush();
  expect(commands("load").at(-1)?.args.command.server).toEqual({enabled:true, addresses:"gpuhost:12330", token:"abc"});
  // Operator: Qwen's decisions read the dictation's earlier sentences.
  await loaded();
  expect(commands("loadCleanup").at(-1)?.args.command).toEqual({action:"loadCleanup", model:"qwen35-4b", decisionContext:true, rewrite:true});
  const { serverStatusText, serverLine, storedServer, guessPlatform } = await import("../src/server");
  expect(serverStatusText(view().server, view().serverStatus)).toBe("Connecting…");
  await emit("serverStatus", {state:"ready", name:"gpuhost", address:"ws://gpuhost:12330", latency:4.4}, "speech");
  expect(serverStatusText(view().server, view().serverStatus)).toBe("Connected to gpuhost · 4 ms. Dictation runs there.");
  await emit("serverStatus", {state:"unavailable", error:"gpuhost: connection refused"}, "speech");
  expect(serverStatusText(view().server, view().serverStatus)).toBe("Not reachable (gpuhost: connection refused). Dictation runs on this Mac.");
  button("Settings").props.onClick();
  expect(button("Keep local models loaded")).toBeUndefined();
  // A result names the server and the calls that fell back.
  await control("start"); await emit("recording"); await control("stop"); await audio();
  const requestId = commands("transcribe")[0].args.command.requestId;
  await emit("result", {requestId, model:"cohere-transcribe", text:"Hello there.", server:{name:"gpuhost", calls:3, localCalls:1, fallback:"decide: no answer in time (decide)"}}, "speech");
  expect(view().runs[0].server).toEqual({name:"gpuhost", calls:3, localCalls:1, fallback:"decide: no answer in time (decide)"});
  expect(serverLine({name:"gpuhost", calls:3, localCalls:0})).toBe("Models on gpuhost");
  expect(serverLine({name:"gpuhost", calls:0, localCalls:4, fallback:"transcribe: unavailable (connection refused)"})).toBe("Models on this Mac: gpuhost unavailable (transcribe: unavailable (connection refused))");
  expect(serverLine(view().runs[0].server!)).toBe("Models on gpuhost, 1 of 4 calls on this Mac (decide: no answer in time (decide))");
  expect(serverLine({calls:0, localCalls:0})).toBe("");
  // Off: the worker drops the connection; without address or token it never connects.
  button("Use an Operator server").props.onChange({target:{checked:false}});
  expect(commands("server").at(-1)?.args.command.server.enabled).toBe(false);
  expect(serverStatusText({enabled:true, addresses:"", token:"x", platform:""})).toBe("Sign in to use the server.");
  // Signed in: the device token stays in the Keychain, never in localStorage; the platform's address is guessed from the engine's.
  const account = {user:"Nick", team:"Acme", device:"Nick's MacBook"};
  expect(storedServer({enabled:true, addresses:"192.0.2.7:12330", token:"drd_secret", platform:"http://192.0.2.7:12332", account}).token).toBe("");
  expect(storedServer({enabled:true, addresses:"gpuhost:12330", token:"old-client-token", platform:""}).token).toBe("old-client-token");
  expect(guessPlatform("192.0.2.7:12330, 198.51.100.20:12330")).toBe("http://192.0.2.7:12332");
  expect(guessPlatform("ws://gpuhost:12330/v1")).toBe("http://gpuhost:12332");
  expect(guessPlatform("")).toBe("");
});

test("a signed-in device keeps its Keychain token when the address changes", async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
  storage.set("operator.server", JSON.stringify({enabled:true, addresses:"192.0.2.7:12330", token:"", platform:"http://192.0.2.7:12332",
    account:{user:"Nick", team:"Nick", device:"nick"}}));
  keychainToken = "drd_device";
  App(); mounted = true; for (const effect of effects) effect(); await flush();
  expect(commands("server").at(-1)?.args.command.server).toMatchObject({enabled:true, addresses:"192.0.2.7:12330", token:"drd_device"});
  button("Settings").props.onClick();
  button("Operator server address").props.onChange({target:{value:"198.51.100.20:12330"}});
  button("Operator server address").props.onBlur();
  expect(commands("server").at(-1)?.args.command.server).toMatchObject({enabled:true, addresses:"198.51.100.20:12330", token:"drd_device"});
  expect(JSON.parse(storage.get("operator.server")!).token).toBe(""); // the token stays out of localStorage
  keychainToken = null;
});

test("Test connection asks the worker and shows each address, the GPU call and where dictation runs", async () => {
  hooks = []; cursor = 0; effects = []; mounted = false; calls = []; listeners = new Map(); storage.clear();
  storage.set("operator.server", JSON.stringify({enabled:true, addresses:"192.0.2.7:12330, 198.51.100.20:12330", token:"abc", platform:""}));
  App(); mounted = true; for (const effect of effects) effect(); await flush();
  await emit("serverStatus", {state:"ready", name:"gpuhost", address:"ws://192.0.2.7:12330", latency:3}, "speech");
  button("Settings").props.onClick();
  button("Test the Operator server connection").props.onClick();
  const requestId = commands("serverTest").at(-1)?.args.command.requestId;
  expect(requestId).toBeTruthy();
  expect(button("Test the Operator server connection").props.disabled).toBe(true);
  // An answer to an older test is ignored.
  await emit("serverTest", {requestId:"old", addresses:[]}, "speech");
  expect(view().serverTest?.result).toBeUndefined();
  await emit("serverTest", {requestId, addresses:[
    {address:"ws://192.0.2.7:12330", ok:true, server:"gpuhost", version:"0.1.0", user:"Nick", roundTrip:3.2},
    {address:"ws://198.51.100.20:12330", error:"no answer"},
  ], gpu:{ok:true, address:"ws://192.0.2.7:12330", call:"language detection", total:41.4, gpu:12.2}}, "speech");
  const { serverTestRows } = await import("../src/server");
  const rows = serverTestRows(view().serverTest!.result!, view().server, view().serverStatus);
  expect(rows).toEqual([
    {title:"192.0.2.7:12330", tone:"success", detail:"gpuhost 0.1.0 accepted Nick's device token · 3 ms round trip."},
    {title:"198.51.100.20:12330", tone:"failed", detail:"No answer."},
    {title:"GPU", tone:"success", detail:"Language detection on gpuhost: 41 ms, 12 ms of it on the GPU."},
    {title:"Dictation now", tone:"success", detail:"Runs on gpuhost. This Mac keeps its models loaded for a fallback."},
  ]);
  expect(button("Test the Operator server connection").props.disabled).toBe(false);
  // Failures, the server gone, and the last dictation's models.
  expect(serverTestRows({addresses:[{address:"ws://gpuhost:12330", error:"the server refused the token"}]}, view().server,
    {state:"unavailable", name:"gpuhost", error:"gpuhost: the server refused the token"}, {name:"gpuhost", calls:0, localCalls:3})).toEqual([
    {title:"gpuhost:12330", tone:"failed", detail:"The server refused the token."},
    {title:"GPU", tone:"neutral", detail:"Not tested: no address works."},
    {title:"Dictation now", tone:"neutral", detail:"Runs on this Mac: gpuhost is not reachable (gpuhost: the server refused the token). Last dictation: Models on this Mac: gpuhost unavailable."},
  ]);
  expect(serverTestRows({addresses:[], error:"off"}, view().server)).toEqual([{title:"Test", tone:"failed", detail:"No server address to test."}]);
  // Another address drops the result.
  button("Operator server address").props.onChange({target:{value:"192.0.2.7:12330"}});
  button("Operator server address").props.onBlur();
  expect(view().serverTest).toBeUndefined();
});

test("signed-in dictation sends its final text and destination once; commands stay local", async () => {
  view().server = { enabled: true, platform: "http://platform.test", addresses: "gpuhost:12330", token: "", account: { user: "Nick", team: "Team", device: "Mac" } };
  await loaded();
  await control("start");
  await emit("recording", { navigationContext: { appId: "com.apple.Safari", appName: "Safari" } });
  await control("stop"); await audio();
  const requestId = commands("transcribe")[0].args.command.requestId;
  const result = { requestId, model: "cohere-transcribe", text: "Finished transcript", language: "en", duration: 12, seconds: 0.4 };
  await emit("result", result, "speech");
  await emit("result", result, "speech");
  const sent = calls.filter(call => call.name === "server_transcript");
  expect(sent).toHaveLength(1);
  expect(sent[0].args.transcript).toMatchObject({ source_id: requestId, text: "Finished transcript", application: "Safari", application_id: "com.apple.Safari", audio_seconds: 12, transcription_seconds: 0.4 });
  await emit("pasted", { requestId });
  await emit("gesture", { gesture: "command" }); await emit("recording");
  await emit("gesture", { gesture: "command" }); await audio();
  const commandId = commands("transcribe").at(-1)!.args.command.requestId;
  await emit("result", { requestId: commandId, text: "Open Safari" }, "speech");
  expect(calls.filter(call => call.name === "server_transcript")).toHaveLength(1);
});
