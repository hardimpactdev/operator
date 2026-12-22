import { test, expect } from "bun:test";
import { newRun, saveRun, readHistory, sanitize, writeHistory, diagnostic } from "../src/routines/history";
test("bounded command history survives reader reload and masks common credentials", () => {
  const data = new Map<string, string>();
  Object.assign(globalThis, { localStorage: { getItem: (k: string) => data.get(k), setItem: (k: string, v: string) => data.set(k, v) } });
  for (let i = 0; i < 105; i++) saveRun(newRun(String(i), "open t3", {}));
  expect(readHistory()).toHaveLength(100); expect(readHistory()[0].id).toBe("104");
  const run = newRun("105", "api_key=hidden", {}); run.decisions.push({ purpose: "test", engine: "laya", version: "v3", milliseconds: 4, input: { password: "secret", text: "Bearer abcdef" } }); saveRun(run);
  expect(diagnostic(readHistory()[0])).not.toContain("hidden"); expect(diagnostic(readHistory()[0])).not.toContain("abcdef");
  expect(sanitize({ html: "private", screenshot: "pixels" })).toEqual({ html: "[redacted]", screenshot: "[redacted]" });
  writeHistory([]); expect(readHistory()).toEqual([]);
});
test("records from the removed Laya and Jev routers still read and render", async () => {
  const { invocationCounts } = await import("../src/routines/history");
  const { visibleSteps } = await import("../src/routines/stepView");
  const data = new Map<string, string>();
  Object.assign(globalThis, { localStorage: { getItem: (k: string) => data.get(k), setItem: (k: string, v: string) => data.set(k, v) } });
  const legacy = { ...newRun("legacy", "T three.", { appId: "com.t3tools.t3code", appName: "T3 Code" }), status: "completed", message: "Laya · Open T3 Code", decisions: [
    { purpose: "command_route", invocation: true, engine: "laya", version: "operator-laya-v3", milliseconds: 54, input: { text: "T three." }, answer: { answers: { operation: { choice: "open" } } } },
    { purpose: "route_outcome", engine: "laya", version: "existing-command-route", milliseconds: 60, input: {}, answer: { action: "open_app", app_id: "com.t3tools.t3code" } },
    { purpose: "command_route", invocation: true, engine: "jev", version: "website-questions-v1", milliseconds: 900, input: {}, reason: "Dictation: Jev request timed out" },
  ] };
  data.set("operator.commandHistory.v1", JSON.stringify([legacy]));
  const [run] = readHistory();
  expect(run.decisions.map(d => d.engine)).toEqual(["laya", "laya", "jev"]);
  expect(invocationCounts(run)).toEqual({ inferenceAttempts: 2, remoteAttempts: 1, localAttempts: 1 });
  expect(visibleSteps(run)).toEqual([]);
  expect(diagnostic(run)).toContain("operator-laya-v3");
});
