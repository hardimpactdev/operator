import { test, expect } from "bun:test";
import { parseLocal, resolvePlan, validatePlan, type Inventory } from "../src/routines/plan";
import { applyCustomTriggers, matchLink, validLink, type CustomTrigger } from "../src/routines/triggers";

const base: Inventory = { apps: [{ id: "com.t3tools.t3code", name: "T3 Code", aliases: ["T3"] }, { id: "com.readdle.smartemail-Mac", name: "Spark", aliases: [] }], displays: [{ id: "1", name: "Screen", contains_pointer: true }], rooms: [{ slug: "orbit", name: "Orbit", aliases: [] }] };
const triggers: CustomTrigger[] = [
  { id: "a", name: "T3 DLF", phrases: ["D3 DLF"], action: { kind: "link", url: "t3code://thread/dlf" } },
  { id: "b", name: "Mail", phrases: [], action: { kind: "app", appId: "com.readdle.smartemail-Mac" } },
  { id: "c", name: "Orbit", phrases: [], action: { kind: "link", url: "raycast://orbit" } },
];
const inventory = applyCustomTriggers(base, triggers);

test("a trigger name or phrase opens its link, however speech spaces it", () => {
  for (const said of ["T3 DLF", "T3DLF.", "d3 dlf", "Open T3 DLF", "t3-dlf"])
    expect(parseLocal(said, inventory)?.steps).toEqual([{ action: "open_link", url: "t3code://thread/dlf" }]);
});

test("custom app aliases work like built-in ones", () => {
  expect(parseLocal("Mail", inventory)?.steps).toEqual([{ action: "activate_app", target: { kind: "app", appId: "com.readdle.smartemail-Mac" } }]);
  expect(parseLocal("open mail on the left", inventory)?.steps.map(s => s.action)).toEqual(["activate_app", "position_window"]);
});

test("your trigger wins over a room of the same name", () => {
  expect(parseLocal("Orbit", inventory)?.steps).toEqual([{ action: "open_link", url: "raycast://orbit" }]);
  expect(parseLocal("Room orbit", inventory)?.steps).toEqual([{ action: "switch_room", room: "orbit" }]);
});

test("links chain with other steps", () => {
  expect(parseLocal("T3 DLF and then open Spark", inventory)?.steps.map(s => s.action)).toEqual(["open_link", "activate_app"]);
});

test("only links you entered can run", () => {
  const plan = validatePlan({ version: 1, steps: [{ action: "open_link", url: "t3code://somewhere-else" }] });
  expect(() => resolvePlan(plan, inventory, {})).toThrow("custom triggers");
  expect(resolvePlan({ version: 1, steps: [{ action: "open_link", url: "t3code://thread/dlf" }] }, inventory, {})[0].url).toBe("t3code://thread/dlf");
});

test("dangerous or malformed links are rejected", () => {
  for (const url of ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "not a url", "t3code://a b"]) expect(validLink(url)).toBe(false);
  for (const url of ["t3code://thread/1", "raycast://extensions/x", "https://example.com"]) expect(validLink(url)).toBe(true);
});

test("an ambiguous or unknown phrase matches no link", () => {
  expect(matchLink("T3", inventory)).toBeUndefined();
  expect(matchLink("DLF", inventory)).toBeUndefined();
});

test("number words in a trigger name count as digits", () => {
  for (const said of ["T three DLF", "D three DLF.", "open t three dlf"])
    expect(parseLocal(said, inventory)?.steps).toEqual([{ action: "open_link", url: "t3code://thread/dlf" }]);
});

test("a phrase linked to a room switches to it, and Rooms gets the room's name", () => {
  const rooms: Inventory = { ...base, rooms: [{ slug: "conn", name: "Conn", aliases: [] }, { slug: "orbit", name: "Orbit", aliases: [] }] };
  const linked = applyCustomTriggers(rooms, [{ id: "r", name: "Khan", phrases: ["Kahn"], action: { kind: "room", room: "conn" } }]);
  for (const said of ["Khan.", "kahn", "switch to Khan", "go to the Kahn", "room khan"])
    expect(parseLocal(said, linked)?.steps).toEqual([{ action: "switch_room", room: "Conn" }]);
  // Words Rooms knows still pass through unchanged.
  expect(parseLocal("Conn", linked)?.steps).toEqual([{ action: "switch_room", room: "conn" }]);
  expect(parseLocal("orbit", linked)?.steps).toEqual([{ action: "switch_room", room: "orbit" }]);
  // A room Rooms no longer lists matches nothing.
  expect(parseLocal("Khan", applyCustomTriggers({ ...base, rooms: [] }, [{ id: "r", name: "Khan", phrases: [], action: { kind: "room", room: "conn" } }]))).toBeUndefined();
});

test("the recording-start app can be moved even when it is not in a scanned folder", () => {
  const plan = parseLocal("Full screen.", base)!;
  const context = { appId: "com.nckrtl.conn.dev.conn", pointerDisplayId: "1" };
  expect(resolvePlan(plan, base, context)[0]).toMatchObject({ action: "position_window", appId: "com.nckrtl.conn.dev.conn", layout: "maximize" });
  expect(() => resolvePlan(parseLocal("Top right", base)!, base, { appId: "com.nckrtl.operator.dev", pointerDisplayId: "1" })).toThrow("missing or unavailable");
  // Another app still has to be installed.
  expect(() => resolvePlan({ version: 1, steps: [{ action: "activate_app", target: { kind: "app", appId: "com.example.gone" } }] }, base, context)).toThrow("missing or unavailable");
});

