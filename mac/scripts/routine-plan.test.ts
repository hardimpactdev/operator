import { test, expect } from "bun:test";
import { parseLocal, resolvePlan, validatePlan, isCompoundOrControl, isRoomRequest, type Inventory } from "../src/routines/plan";
/** A plan that only opens one named app. */
const localOpenPlan = (text: string, inventory: Inventory) => {
  const plan = parseLocal(text, inventory); const step = plan?.steps.length === 1 ? plan.steps[0] : undefined;
  return step?.action === "activate_app" && step.target.kind === "app" ? plan : undefined;
};
const inventory: Inventory = { apps: [
  { id: "com.t3tools.t3code", name: "T3 Code (Alpha)", aliases: ["t3", "d3", "t3 code"] },
  { id: "com.anthropic.claudefordesktop", name: "Claude", aliases: [] },
  { id: "org.test.research", name: "Research and Development", aliases: [] },
], displays: [{ id: "1", name: "Test display", contains_pointer: true }] };

test("compound steps bind its to previous app and capture current separately", () => {
  const plan = parseLocal("Open T3 Code and open its browser", inventory)!;
  expect(plan.steps).toHaveLength(2);
  const steps = resolvePlan(plan, inventory, { appId: "com.anthropic.claudefordesktop" });
  expect(steps.map(s => s.appId)).toEqual(["com.t3tools.t3code", "com.t3tools.t3code"]);
  expect(steps[1].control).toBe("integrated_browser");
  const another = parseLocal("open t3 then move this app to the right", inventory)!;
  expect(resolvePlan(another, inventory, { appId: "com.anthropic.claudefordesktop" })[1].appId).toBe("com.anthropic.claudefordesktop");
});
test("AND in an installed name is not a separator", () => {
  expect(parseLocal("Open Research and Development", inventory)?.steps).toHaveLength(1);
  expect(parseLocal("Search for research and development", inventory)).toBeUndefined();
});
test("unrecognized tails, quotes, narration and negation never become partial plans", () => {
  for (const request of ["Don't open T3 and its browser", "I said open T3", 'Type "open T3 and open its browser"', "Open T3 and delete my files", "Open T3 then send a message", "Open Claude and open the unknown thing"]) expect(parseLocal(request, inventory)).toBeUndefined();
});
test("placement and multi-step order are retained", () => {
  const plan = parseLocal("Open T3 on the right and then open its integrated browser", inventory)!;
  const steps = resolvePlan(plan, inventory, {});
  expect(steps.map(s => s.action)).toEqual(["activate_app", "position_window", "ensure_control"]);
  expect(steps[1].layout).toBe("right_half"); expect(steps[1].displayId).toBe("1");
});
test("unknown app, ambiguous alias and missing reference fail closed", () => {
  expect(parseLocal("Open Missing and open its browser", inventory)).toBeUndefined();
  expect(() => resolvePlan(parseLocal("Open its browser", inventory), inventory, {})).toThrow();
  const duplicate = { ...inventory, apps: [...inventory.apps, { id: "other.t3", name: "Other", aliases: ["t3"] }] };
  expect(parseLocal("Open T3", duplicate)).toBeUndefined();
});
test("schemas reject arbitrary execution and absent display or control adapters", () => {
  expect(() => validatePlan({ version: 1, steps: [{ action: "shell", target: { kind: "current" }, command: "whoami" }] })).toThrow();
  expect(() => validatePlan({ version: 1, steps: [{ action: "activate_app", target: { kind: "current" }, x: 1 }] })).toThrow();
  expect(() => resolvePlan(parseLocal("Open Claude and open its browser", inventory), inventory, {})).toThrow("adapter");
  expect(() => resolvePlan({ version: 1, steps: [{ action: "position_window", target: { kind: "current" }, layout: "left_half", displayId: "gone" }] }, inventory, { appId: "com.t3tools.t3code" })).toThrow("display");
});

test("app opening with inline alignment preserves half-screen placement", () => {
  const apps = {...inventory, apps:[...inventory.apps,{id:"test.spark",name:"Spark",aliases:[]}]};
  for (const phrase of ["Open Spark align-left", "Open Spark align left", "Open Spark and align left"]) {
    expect(isCompoundOrControl(phrase)).toBe(true);
    const steps=resolvePlan(parseLocal(phrase,apps),apps,{});
    expect(steps.map(s=>s.action)).toEqual(["activate_app","position_window"]);
    expect(steps[1].layout).toBe("left_half");
    expect(steps[1].appId).toBe("test.spark");
  }
  expect(parseLocal("Open Spark align left and delete mail",apps)).toBeUndefined();
});


test("bare directions route locally and bind the recording app and pointer display", () => {
  for (const [phrase, layout] of Object.entries({Right:"right_half", "Left.":"left_half", Top:"top_half", Bottom:"bottom_half", "Top-right":"top_right", "top left":"top_left", "Bottom-right!":"bottom_right", "bottom-left":"bottom_left", "right half":"right_half", "top right corner":"top_right"})) {
    expect(isCompoundOrControl(phrase)).toBe(true);
    const plan = parseLocal(phrase, inventory)!;
    expect(plan.steps).toEqual([{action:"position_window",target:{kind:"current"},layout}]);
    expect(resolvePlan(plan,inventory,{appId:"com.anthropic.claudefordesktop",pointerDisplayId:"1"})[0]).toMatchObject({appId:"com.anthropic.claudefordesktop",displayId:"1",layout});
  }
  expect(resolvePlan(parseLocal("Open T3 and then top-right",inventory),inventory,{})[1]).toMatchObject({appId:"com.t3tools.t3code",layout:"top_right"});
  expect(() => resolvePlan(parseLocal("Right",inventory),inventory,{})).toThrow("target");
  for(const phrase of ["right now", "the right thing", "Don't go right", "top right is fine", "Right right", "leftovers"]) {
    expect(isCompoundOrControl(phrase)).toBe(false);
    expect(parseLocal(phrase,inventory)).toBeUndefined();
  }
});


test("opening derives unique shorthand from names without stored aliases", () => {
 const apps:Inventory={...inventory,apps:inventory.apps.map(a=>({...a,aliases:[]}))};
 for(const phrase of ["T3", "Claude", "Open T3", "Open T3 Code", "Open Claude.", "Launch Claude"]) {
   expect(localOpenPlan(phrase,apps)?.steps[0].action).toBe("activate_app");
 }
 for(const phrase of ["T", "Claud", "Claude please", "T3 and delete files", "Open T", "Open Claud", "Open claude.ai", "Open Claude please and delete files", "Don't open Claude", 'Type "Open Claude"', "I open Claude", "Open missing"]) expect(localOpenPlan(phrase,apps)).toBeUndefined();
 const ambiguous={...apps,apps:[...apps.apps,{id:"test.t3other",name:"T3 Studio",aliases:[]}]};
 expect(localOpenPlan("Open T3",ambiguous)).toBeUndefined();
 expect(localOpenPlan("T3",ambiguous)).toBeUndefined();
 expect(localOpenPlan("Open T3 Code",ambiguous)?.steps[0].target).toEqual({kind:"app",appId:"com.t3tools.t3code"});
 const exact={...ambiguous,apps:[...ambiguous.apps,{id:"test.t3exact",name:"T3",aliases:[]}]};
 expect(localOpenPlan("Open T3",exact)?.steps[0].target).toEqual({kind:"app",appId:"test.t3exact"});
});

test("room <name> switches to any room and passes the room words through", () => {
  for (const [request, room] of [["Room DLF", "dlf"], ["room dlf leden.", "dlf leden"], ["Room the Deep Work", "deep work"], ["Room R&D", "r&d"], ["room D.L.F.", "d.l.f"], ["room R and D", undefined]]) {
    if (room === undefined) { expect(parseLocal(request, inventory)).toBeUndefined(); continue; }
    expect(parseLocal(request, inventory)?.steps).toEqual([{ action: "switch_room", room }]);
    expect(isRoomRequest(request)).toBe(true);
    expect(isCompoundOrControl(request)).toBe(true);
  }
  // A known room may have "and" in its name.
  expect(parseLocal("room R and D", { ...inventory, rooms: [{ slug: "rnd", name: "R and D", aliases: [] }] })?.steps).toEqual([{ action: "switch_room", room: "r and d" }]);
  // The word "room" with a switching verb also passes any name through.
  for (const request of ["Switch to the DLF room", "go to DLF room", "open the DLF room", "Switch to room DLF", "switch room dlf.", "Show my DLF room"]) {
    expect(parseLocal(request, inventory)?.steps).toEqual([{ action: "switch_room", room: "dlf" }]);
    expect(isRoomRequest(request)).toBe(true);
  }
  for (const request of ["Switch to DLF", "Switch DLF", "DLF room", "open rooms", "clean the room", "room", "room --space 2", "switch to the room", "Tell him to go to room DLF"]) {
    expect(parseLocal(request, inventory)?.steps.some(s => s.action === "switch_room") ?? false).toBe(false);
  }
});
test("a room switch chains with app steps but never becomes 'it'", () => {
  const plan = parseLocal("room dlf and then open T3 on the right", inventory)!;
  const steps = resolvePlan(plan, inventory, { appId: "com.anthropic.claudefordesktop" });
  expect(steps.map(s => s.action)).toEqual(["switch_room", "activate_app", "position_window"]);
  expect(steps[0]).toEqual({ action: "switch_room", room: "dlf", appId: "com.nckrtl.rooms" });
  expect(steps[2].appId).toBe("com.t3tools.t3code");
  expect(() => resolvePlan(parseLocal("room dlf and move it left", inventory), inventory, {})).toThrow();
});
test("room steps accept only plain room names", () => {
  expect(validatePlan({ version: 1, steps: [{ action: "switch_room", room: "dlf leden" }] }).steps).toHaveLength(1);
  for (const room of ["", " dlf", "--space", "dlf; rm -rf ~", "a/b", "x".repeat(81), 3]) {
    expect(() => validatePlan({ version: 1, steps: [{ action: "switch_room", room }] })).toThrow();
  }
  expect(() => validatePlan({ version: 1, steps: [{ action: "switch_room", room: "dlf", target: { kind: "current" } }] })).toThrow();
});
test("a known room's bare name switches rooms; open keeps the app", () => {
  const withRooms: Inventory = { ...inventory, apps: [...inventory.apps, { id: "dev.example.roomsapp", name: "Orbit", aliases: [] }], rooms: [{ slug: "orbit", name: "Orbit", aliases: [] }, { slug: "dlf", name: "DLF Leden", aliases: ["leden"] }] };
  const room = (request: string) => parseLocal(request, withRooms)?.steps;
  for (const [request, words] of [["Orbit", "orbit"], ["orbit.", "orbit"], ["Leden", "leden"], ["dlf", "dlf"], ["DLF Leden", "dlf leden"], ["Room Orbit", "orbit"]]) {
    expect(room(request)).toEqual([{ action: "switch_room", room: words }]);
    expect(isRoomRequest(request, withRooms)).toBe(true);
  }
  expect(room("Open Orbit")).toEqual([{ action: "activate_app", target: { kind: "app", appId: "dev.example.roomsapp" } }]);
  expect(room("orbit and open T3")?.map(s => s.action)).toEqual(["switch_room", "activate_app"]);
  // The maintainer's own words, which went to dictation or moved a window: "Switch Orbit", "Switch DLF".
  for (const [request, words] of [["Switch Orbit", "orbit"], ["Switch DLF", "dlf"], ["Switch to Orbit.", "orbit"], ["Switch, Orbit.", "orbit"], ["switch over to the orbit", "orbit"], ["Go to Orbit", "orbit"], ["Back to orbit", "orbit"], ["Enter Leden", "leden"], ["Switch or bit", "or bit"], ["Orbit room", "orbit"], ["Switch orbit room.", "orbit"], ["Switch to the orbit room.", "orbit"]]) {
    expect(room(request)).toEqual([{ action: "switch_room", room: words }]);
    expect(isRoomRequest(request, withRooms)).toBe(true);
  }
  expect(room("switch to orbit and open T3")?.map(s => s.action)).toEqual(["switch_room", "activate_app"]);
  for (const request of ["Switch to Claude", "Switch", "Claude", "move orbit left", "Open Orbit"]) expect(room(request)?.some(s => s.action === "switch_room") ?? false).toBe(false);
  // A room whose own name ends in "room" keeps it.
  for (const request of ["War room", "Switch to the war room", "Open the war room"]) {
    expect(parseLocal(request, { ...inventory, rooms: [{ slug: "war-room", name: "War Room", aliases: [] }] })?.steps).toEqual([{ action: "switch_room", room: "war room" }]);
  }
  // Without Rooms' list, only "room <name>" switches rooms.
  expect(parseLocal("Orbit", inventory)).toBeUndefined();
  expect(isRoomRequest("Orbit")).toBe(false);
});

// Local rules that replaced the Laya and Jev routers on 2026-09-30.
const apps: Inventory = { apps: [
  { id: "com.t3tools.t3code", name: "T3 Code (Alpha)", aliases: ["T3", "D3", "T3 Code", "D3 Code"] },
  { id: "com.anthropic.claudefordesktop", name: "Claude", aliases: [] },
  { id: "com.google.Chrome", name: "Google Chrome", aliases: [] },
  { id: "com.apple.Safari", name: "Safari", aliases: [] },
  { id: "com.apple.Notes", name: "Notes", aliases: [] },
], displays: [{ id: "1", name: "Built-in Retina Display", builtin: true, primary: true, contains_pointer: true, x: 0, y: 0, width: 1512, height: 982 }], rooms: [{ slug: "dlf", name: "DLF", aliases: [] }] };
const steps = (text: string, inventory: Inventory = apps) => parseLocal(text, inventory)?.steps;
const t3 = { kind: "app", appId: "com.t3tools.t3code" };
const open = (appId: string) => ({ action: "activate_app", target: { kind: "app", appId } });

test("spoken variants of T3 open T3 Code; number words and a final period do not matter", () => {
  for (const said of ["T3", "T3.", "T three.", "t three", "D3", "D three", "T3 Code", "D3 Code", "T three code", "d3 code.", "Open T three", "Launch D three code"])
    expect(steps(said)).toEqual([open("com.t3tools.t3code")]);
  // Ambiguous aliases never take the fast path.
  const twice = { ...apps, apps: [...apps.apps, { id: "other.t3", name: "Other", aliases: ["T3"] }] };
  for (const said of ["T three", "T3 left", "T3 full screen", "Close T3"]) expect(steps(said, twice)).toBeUndefined();
  for (const said of ["T", "T three D", "D three D left.", "T3 please", "Three"]) expect(steps(said)).toBeUndefined();
});

test("<app> <direction> opens the app and places it on the pointer display", () => {
  for (const [said, appId, layout] of [["T3 left", "com.t3tools.t3code", "left_half"], ["D three left.", "com.t3tools.t3code", "left_half"], ["T three on the right", "com.t3tools.t3code", "right_half"],
    ["Chrome top right", "com.google.Chrome", "top_right"], ["Chrome top-right corner", "com.google.Chrome", "top_right"], ["Claude to the bottom half of the screen", "com.anthropic.claudefordesktop", "bottom_half"],
    ["Open T3 left", "com.t3tools.t3code", "left_half"], ["T3 Code left", "com.t3tools.t3code", "left_half"]] as const) {
    expect(steps(said)).toEqual([open(appId), { action: "position_window", target: { kind: "previous" }, layout }]);
    expect(resolvePlan(parseLocal(said, apps), apps, { appId: "com.apple.Notes", pointerDisplayId: "1" })[1]).toMatchObject({ appId, layout, displayId: "1" });
  }
  for (const said of ["left T3", "T3 lefty", "the right thing", "Chrome is on the left"]) expect(steps(said)).toBeUndefined();
});

test("full screen and maximize fill the usable area of the recording-start or named app", () => {
  for (const said of ["Full screen.", "Fullscreen", "full-screen", "Maximize", "Maximized!"]) {
    expect(steps(said)).toEqual([{ action: "position_window", target: { kind: "current" }, layout: "maximize" }]);
    expect(isCompoundOrControl(said)).toBe(true);
    expect(resolvePlan(parseLocal(said, apps), apps, { appId: "com.anthropic.claudefordesktop", pointerDisplayId: "1" })[0]).toMatchObject({ appId: "com.anthropic.claudefordesktop", layout: "maximize", displayId: "1" });
  }
  for (const said of ["T3 full screen", "D three fullscreen.", "Maximize Chrome", "Full screen T3"]) expect(steps(said)?.map(s => s.action)).toEqual(["activate_app", "position_window"]);
  expect(steps("Maximize this app")).toEqual([{ action: "position_window", target: { kind: "current" }, layout: "maximize" }]);
  // Without a recording-start app there is nothing to maximize.
  expect(() => resolvePlan(parseLocal("Full screen", apps), apps, {})).toThrow();
  for (const said of ["full screen mode is nice", "maximize profits"]) expect(steps(said)).toBeUndefined();
});

test("room grammar keeps priority over the new app rules", () => {
  expect(steps("Switch DLF")).toEqual([{ action: "switch_room", room: "dlf" }]);
  expect(steps("DLF")).toEqual([{ action: "switch_room", room: "dlf" }]);
  expect(steps("Room DLF and T3 left")?.map(s => s.action)).toEqual(["switch_room", "activate_app", "position_window"]);
});

test("close, quit, force quit and kill use the named or recording-start app", () => {
  for (const [said, action, target] of [["Close T3", "close_window", t3], ["close the T3 window", "close_window", t3], ["Close window", "close_window", { kind: "current" }], ["Close the window.", "close_window", { kind: "current" }],
    ["close this window", "close_window", { kind: "current" }], ["Close", "close_window", { kind: "current" }], ["Quit Chrome", "quit_app", { kind: "app", appId: "com.google.Chrome" }], ["Quit.", "quit_app", { kind: "current" }],
    ["quit the app", "quit_app", { kind: "current" }], ["Force quit T3", "kill_app", t3], ["force-quit D three", "kill_app", t3], ["Kill T3", "kill_app", t3], ["Force quit", "kill_app", { kind: "current" }]] as const)
    expect(steps(said)).toEqual([{ action, target }]);
  expect(resolvePlan(parseLocal("Quit", apps), apps, { appId: "com.google.Chrome" })[0]).toMatchObject({ action: "quit_app", appId: "com.google.Chrome" });
  for (const said of ["Close Missing", "quit smoking", "Don't quit T3"]) expect(steps(said)).toBeUndefined();
});

// Synthetic display inventories of different Macs (AppKit points, y grows upward).
const laptop = { id: "1", name: "Built-in Retina Display", builtin: true, primary: true, contains_pointer: true, x: 0, y: 0, width: 1512, height: 982 };
const single: Inventory = { ...apps, displays: [laptop] };
const withLG: Inventory = { ...apps, displays: [{ ...laptop, primary: false, x: -1512 }, { id: "2", name: "LG HDR 4K", builtin: false, primary: true, x: 0, y: 0, width: 2560, height: 1440 }] };
const threeDells: Inventory = { ...apps, displays: [{ ...laptop, primary: false, x: -3024 }, { id: "2", name: "DELL U2723QE", builtin: false, primary: true, x: -1280, y: 0, width: 1280, height: 720 }, { id: "3", name: "DELL U2723QE", builtin: false, primary: false, x: 0, y: 0, width: 1280, height: 720 }] };
const stacked: Inventory = { ...apps, displays: [{ ...laptop, primary: false }, { id: "2", name: "Pro Display XDR", builtin: false, primary: true, x: -748, y: 982, width: 3008, height: 1692 }, ] };
const moved = (said: string, inventory: Inventory) => {
  const plan = parseLocal(said, inventory);
  return plan?.steps.flatMap(s => s.action === "position_window" ? [{ layout: s.layout, displayId: s.displayId }] : []);
};

test("displays are named by the words of their own names, never by a built-in list", () => {
  expect(moved("T3 to the LG", withLG)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("Chrome left on the LG", withLG)).toEqual([{ layout: "left_half", displayId: "2" }]);
  expect(moved("T three full screen on the LG monitor", withLG)).toEqual([{ layout: "maximize", displayId: "2" }]);
  expect(steps("Move T3 to the LG", withLG)).toEqual([{ action: "position_window", target: t3, displayId: "2" }]);
  expect(steps("Move this to the LG", withLG)).toEqual([{ action: "position_window", target: { kind: "current" }, displayId: "2" }]);
  expect(steps("Move to the LG", withLG)).toEqual([{ action: "position_window", target: { kind: "current" }, displayId: "2" }]);
  expect(moved("Open T3 on the Pro Display", stacked)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("T3 to the XDR", stacked)).toEqual([{ layout: undefined, displayId: "2" }]);
  // Unknown, disconnected or ambiguous displays leave no local plan.
  for (const [said, inventory] of [["T3 to the XDR", withLG], ["T3 to the Studio", withLG], ["T3 to the Dell", threeDells], ["T3 to the display", withLG], ["T3 to the LG", single]] as const) expect(steps(said, inventory)).toBeUndefined();
  expect(resolvePlan(parseLocal("Chrome left on the LG", withLG), withLG, { pointerDisplayId: "1" })[1]).toMatchObject({ appId: "com.google.Chrome", layout: "left_half", displayId: "2" });
});

test("generic display words work on any Mac when they are unambiguous", () => {
  for (const said of ["T3 to the laptop", "T3 on the built-in display", "T3 to the MacBook screen"]) {
    expect(moved(said, single)).toEqual([{ layout: undefined, displayId: "1" }]);
    expect(moved(said, withLG)).toEqual([{ layout: undefined, displayId: "1" }]);
    expect(moved(said, threeDells)).toEqual([{ layout: undefined, displayId: "1" }]);
  }
  expect(moved("T3 to the main screen", withLG)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("T3 to the primary display", threeDells)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("T3 to the external display", withLG)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(steps("T3 to the external display", threeDells)).toBeUndefined();
  // "The other screen" needs exactly two displays; the helper picks the one the window is not on.
  expect(moved("T3 to the other screen", withLG)).toEqual([{ layout: undefined, displayId: "other" }]);
  expect(resolvePlan(parseLocal("T3 left on the other screen", withLG), withLG, {})[1]).toMatchObject({ layout: "left_half", displayId: "other" });
  for (const inventory of [single, threeDells]) expect(steps("T3 to the other screen", inventory)).toBeUndefined();
  expect(() => resolvePlan({ version: 1, steps: [{ action: "position_window", target: t3, displayId: "other" }] } as never, threeDells, {})).toThrow("display");
  // Sides follow the actual arrangement and must be unambiguous.
  expect(moved("T3 to the left screen", withLG)).toEqual([{ layout: undefined, displayId: "1" }]);
  expect(moved("T3 to the right-hand screen", withLG)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("T3 to the left screen", threeDells)).toEqual([{ layout: undefined, displayId: "1" }]);
  expect(moved("T3 to the right screen", threeDells)).toEqual([{ layout: undefined, displayId: "3" }]);
  expect(moved("T3 to the upper screen", stacked)).toEqual([{ layout: undefined, displayId: "2" }]);
  expect(moved("T3 on the bottom screen", stacked)).toEqual([{ layout: undefined, displayId: "1" }]);
  for (const [said, inventory] of [["T3 to the left screen", stacked], ["T3 to the upper screen", withLG], ["T3 to the left screen", single], ["T3 to the laptop", { ...apps, displays: [{ id: "9", name: "Studio Display", builtin: false }] }]] as const) expect(steps(said, inventory)).toBeUndefined();
  // "Left screen" is a display; "left" alone is a layout.
  expect(moved("T3 to the left", withLG)).toEqual([{ layout: "left_half", displayId: undefined }]);
});

test("a spoken web address opens only when it is the request's sole candidate, said in full", () => {
  const web = (urls: string[]): Inventory => ({ ...apps, urls });
  for (const said of ["Open github dot com", "go to github.com.", "github dot com", "Visit GitHub.com", "OpenGithub.com"])
    expect(steps(said, web(["https://github.com/"]))).toEqual([{ action: "open_url", url: "https://github.com/" }]);
  expect(steps("Open github dot com in Safari", web(["https://github.com/"]))).toEqual([{ action: "open_url", url: "https://github.com/", browserId: "com.apple.Safari" }]);
  expect(steps("Go to example.com in the Chrome browser", web(["https://example.com/"]))).toEqual([{ action: "open_url", url: "https://example.com/", browserId: "com.google.Chrome" }]);
  expect(steps("Open example.com/Docs", web(["https://example.com/Docs"]))).toEqual([{ action: "open_url", url: "https://example.com/Docs" }]);
  for (const [said, urls] of [["Open dutch laravel foundation dot nl", ["https://dutchlaravelfoundation.nl/", "https://laravelfoundation.nl/", "https://foundation.nl/"]], ["Open github dot com please", ["https://github.com/"]],
    ["Open github dot com in Notes", ["https://github.com/"]], ["Open github dot com", []], ["Open the website github dot com", ["https://github.com/"]], ["Open github dot com", ["javascript:alert(1)"]]] as const)
    expect(steps(said, web([...urls]))).toBeUndefined();
  expect(resolvePlan(parseLocal("Open github dot com in Safari", web(["https://github.com/"])), apps, {})[0]).toMatchObject({ action: "open_url", url: "https://github.com/", browserId: "com.apple.Safari", appId: "com.apple.Safari" });
  expect(() => resolvePlan({ version: 1, steps: [{ action: "open_url", url: "https://github.com/", browserId: "org.mozilla.firefox" }] }, apps, {})).toThrow("browser");
  for (const url of ["javascript:alert(1)", "file:///etc/passwd", "https://user:pass@example.com/", "https://localhost/", "t3code://thread/1"]) expect(() => validatePlan({ version: 1, steps: [{ action: "open_url", url }] })).toThrow();
  expect(() => validatePlan({ version: 1, steps: [{ action: "open_url", url: "https://github.com/", browserId: "com.example.evil" }] })).toThrow();
});
