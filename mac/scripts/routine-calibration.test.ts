import { test, expect } from "bun:test";
import { hints, takes } from "../src/routines/calibration";
import type { Inventory } from "../src/routines/plan";

const base: Inventory = {
  apps: [{ id: "com.nckrtl.conn", name: "Conn", aliases: [] }, { id: "com.spotify.client", name: "Spotify", aliases: [] }],
  displays: [{ id: "1", name: "Screen", contains_pointer: true }],
  rooms: [{ slug: "conn", name: "Conn", aliases: [] }, { slug: "spark", name: "Spark", aliases: [] }],
};
const room = { kind: "room" as const, room: "conn" };

test("there is a prompt for every take", () => {
  expect(hints("room", "Conn")).toHaveLength(takes);
  expect(hints("app", "Conn").some(h => h.includes("Open Conn"))).toBe(true);
});

test("prints go to a folder named after the target, safe as a path", async () => {
  const { printFolder } = await import("../src/routines/calibration");
  expect(printFolder(room)).toBe("room-conn");
  expect(printFolder({ kind: "app", appId: "com.nckrtl.conn" })).toBe("app-com.nckrtl.conn");
  expect(printFolder({ kind: "room", room: "../x y" })).toBe("room-..-x-y");
});

test("a print match runs only when close enough, and only for a target that still exists", async () => {
  const { printPlan, printLimit } = await import("../src/routines/calibration");
  expect(printPlan({ target: "room-conn", distance: 0.14 }, base)?.steps).toEqual([{ action: "switch_room", room: "Conn" }]);
  expect(printPlan({ target: "app-com.spotify.client", distance: 0.2 }, base)?.steps).toEqual([{ action: "activate_app", target: { kind: "app", appId: "com.spotify.client" } }]);
  expect(printPlan({ target: "room-conn", distance: printLimit }, base)).toBeUndefined();
  expect(printPlan({ target: "room-gone", distance: 0.1 }, base)).toBeUndefined();
  expect(printPlan({ target: "plain", distance: 0.1 }, base)).toBeUndefined();
});
