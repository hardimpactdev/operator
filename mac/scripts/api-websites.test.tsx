import { beforeEach, expect, mock, test } from "bun:test";
// Settings → Local API's website list (src/ApiWebsites.tsx) against a fake Rust side.
let hooks: any[] = [], cursor = 0, effects: (() => any)[] = [], mounted = false;
const jsx = (type: any, props: any) => ({ type, props });
mock.module("react/jsx-runtime", () => ({ jsx, jsxs: jsx, Fragment: "fragment" }));
mock.module("react/jsx-dev-runtime", () => ({ jsxDEV: jsx, Fragment: "fragment" }));
mock.module("react", () => ({
  useState(initial: any) { const index = cursor++; if (!(index in hooks)) hooks[index] = typeof initial === "function" ? initial() : initial; return [hooks[index], (value: any) => { hooks[index] = typeof value === "function" ? value(hooks[index]) : value; }]; },
  useRef(initial: any) { const index = cursor++; return hooks[index] ??= { current: initial }; },
  useEffect(effect: () => any) { if (!mounted) effects.push(effect); },
  useLayoutEffect() {}, useCallback(callback: any) { return callback; }, useMemo(factory: () => any) { return factory(); }, memo(component: any) { return component; },
  Fragment: "fragment",
}));
mock.module("lucide-react", () => ({ X: "x", ChevronRight: "i", Check: "i", Copy: "i", Square: "i", Circle: "i", Minus: "i", Ellipsis: "i" }));
// The Rust side: a list, the ask switch, activity, and Entry::parse's refusals.
let rust: { allowed: string[]; ask: boolean; activity: any[] };
let calls: { name: string; args: any }[] = [];
mock.module("@tauri-apps/api/core", () => ({
  isTauri: () => true,
  invoke: async (name: string, args: any) => {
    calls.push({ name, args });
    if (name === "control_origins") return { allowed: rust.allowed.map(entry => ({ entry, detail: `covers ${entry}` })), ask: rust.ask, activity: rust.activity, timeoutSeconds: 60 };
    if (name === "set_control_ask") { rust.ask = args.ask; return; }
    if (name === "remove_control_origin") { rust.allowed = rust.allowed.filter(e => e !== args.entry); return; }
    if (name === "add_control_origin") {
      const entry = args.entry.trim().toLowerCase();
      if (entry === "*.com") throw "*.com would allow websites of many owners. Use at least *.example.com.";
      if (rust.allowed.includes(entry)) throw `${entry} is already in the list.`;
      rust.allowed.push(entry);
      return entry;
    }
    throw new Error(`unexpected ${name}`);
  },
}));
const { ApiWebsites, ago, patternBase } = await import("../src/ApiWebsites");
const flush = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };
function render() { cursor = 0; return ApiWebsites(); }
function all(predicate: (node: any) => boolean) {
  const found: any[] = [];
  const walk = (node: any) => {
    if (Array.isArray(node)) return node.forEach(walk);
    if (!node || typeof node !== "object" || !node.props) return;
    if (predicate(node)) found.push(node);
    for (const value of Object.values(node.props)) walk(value);
  };
  walk(render());
  return found;
}
const find = (label: string) => all(node => node.props["aria-label"] === label)[0];
const text = (node: any): string => typeof node === "string" || typeof node === "number" ? String(node) : Array.isArray(node) ? node.map(text).join("") : node?.props ? text(node.props.children) : "";
const rows = () => all(node => node.props.title !== undefined && node.type?.name === "Row");
let stop: (() => void) | undefined;
beforeEach(async () => {
  stop?.();
  hooks = []; cursor = 0; effects = []; mounted = false; calls = [];
  rust = { allowed: ["http://tool.test:8000", "*.abc.test"], ask: true, activity: [
    { origin: "http://tool.test:8000", last: Date.now(), count: 3, outcome: "allowed", action: "start dictation" },
    { origin: "https://evil.example", last: Date.now() - 5 * 60_000, count: 1, outcome: "denied", action: "read the dictation status" },
  ] };
  render(); mounted = true;
  for (const effect of effects) stop = effect();
  await flush();
});

test("shows the ask switch, the allowed list with descriptions, and the activity", () => {
  expect(find("Ask when a website wants access").props.checked).toBe(true);
  const titles = rows().map(row => text(row.props.title));
  expect(titles).toContain("http://tool.test:8000");
  expect(titles).toContain("*.abc.test");
  expect(rows().find(row => text(row.props.title) === "*.abc.test").props.detail).toBe("covers *.abc.test");
  expect(find("Remove *.abc.test")).toBeDefined();
  const denied = rows().filter(row => text(row.props.title) === "https://evil.example")[0];
  expect(denied.props.detail).toBe("Denied · 1 request · 5 min ago · read the dictation status");
  expect(find("Allow https://evil.example")).toBeDefined();
  // Allowed origins get no Allow button.
  expect(find("Allow http://tool.test:8000")).toBeUndefined();
});
test("the ask switch saves", async () => {
  find("Ask when a website wants access").props.onChange({ target: { checked: false } });
  await flush();
  expect(calls.find(c => c.name === "set_control_ask")?.args).toEqual({ ask: false });
  expect(find("Ask when a website wants access").props.checked).toBe(false);
  expect(rows().find(row => row.props.title === "Ask when a website wants access").props.detail).toBe("Websites that are not listed are refused.");
});
test("removing an entry", async () => {
  find("Remove http://tool.test:8000").props.onClick();
  await flush();
  expect(calls.find(c => c.name === "remove_control_origin")?.args).toEqual({ entry: "http://tool.test:8000" });
  expect(find("Remove http://tool.test:8000")).toBeUndefined();
  // It stays in the activity; its last request was allowed, so it offers no Allow button.
  expect(find("Allow http://tool.test:8000")).toBeUndefined();
});
test("adding validates in Rust and shows the reason", async () => {
  expect(find("Add website").props.disabled).toBe(true);
  find("Website to allow").props.onChange({ target: { value: "*.com" } });
  expect(find("Add website").props.disabled).toBe(false);
  find("Add website").props.onClick();
  await flush();
  const alert = all(node => node.props.role === "alert")[0];
  expect(text(alert)).toContain("Use at least *.example.com");
  expect(find("Website to allow").props.value).toBe("*.com");
  // Editing clears the message; Return adds.
  find("Website to allow").props.onChange({ target: { value: "http://myapp.test:8000" } });
  expect(all(node => node.props.role === "alert")).toHaveLength(0);
  find("Website to allow").props.onKeyDown({ key: "Enter" });
  await flush();
  expect(rust.allowed).toContain("http://myapp.test:8000");
  expect(find("Website to allow").props.value).toBe("");
  expect(find("Remove http://myapp.test:8000")).toBeDefined();
});
test("a subdomain pattern offers the domain itself", async () => {
  find("Website to allow").props.onChange({ target: { value: "*.shop.test" } });
  find("Add website").props.onClick();
  await flush();
  expect(text(rows().find(row => row.props.detail === "That pattern does not include shop.test itself.")?.props.detail)).toContain("shop.test");
  find("Add shop.test").props.onClick();
  await flush();
  expect(rust.allowed.slice(-2)).toEqual(["*.shop.test", "shop.test"]);
  expect(find("Add shop.test")).toBeUndefined();
  // *.test has no domain to offer.
  find("Website to allow").props.onChange({ target: { value: "*.test" } });
  find("Add website").props.onClick();
  await flush();
  expect(all(node => String(node.props["aria-label"]).startsWith("Add ") && node.props["aria-label"] !== "Add website")).toHaveLength(0);
});
test("allowing a denied website from the activity list", async () => {
  find("Allow https://evil.example").props.onClick();
  await flush();
  expect(rust.allowed).toContain("https://evil.example");
  expect(find("Allow https://evil.example")).toBeUndefined();
});
test("helpers", () => {
  expect(ago(1_000_000, 1_030_000)).toBe("just now");
  expect(ago(0, 125_000)).toBe("2 min ago");
  expect(patternBase("*.abc.test")).toBe("abc.test");
  expect(patternBase("https://*.abc.test:8443")).toBe("abc.test");
  expect(patternBase("*.test")).toBeUndefined();
  expect(patternBase("http://abc.test")).toBeUndefined();
});
