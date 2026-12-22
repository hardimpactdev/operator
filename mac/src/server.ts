/** Settings → Operator server: another machine runs Operator's speech models (server/README.md),
 *  this Mac runs them when the server cannot be reached (whisper/…/Server/ServerClient.swift). */
export type ServerSettings = {
  enabled: boolean;
  /** "host:port" or ws:// addresses, tried in order (e.g. the LAN address first, then the VPN's). */
  addresses: string;
  /** The device token. Signed in: from the Keychain (server_account.rs), never stored here.
   *  An older hand-entered client token still works until this Mac signs in. */
  token: string;
  /** The Operator platform this Mac signs in to (its web address, e.g. https://operator.example.com). */
  platform: string;
  /** Who this Mac is signed in as, shown in Settings. */
  account?: ServerAccount;
};
export type ServerAccount = { user: string; team: string; device: string };
export const noServer: ServerSettings = { enabled: false, addresses: "", token: "", platform: "" };

/** What goes to localStorage: a signed-in device's token stays in the Keychain. */
export function storedServer(settings: ServerSettings): ServerSettings {
  return settings.account ? { ...settings, token: "" } : settings;
}

/** The platform's address guessed from the engine's (same host, port 12332), for the sign-in field. */
export function guessPlatform(addresses: string) {
  const host = addresses.split(",")[0]?.trim().replace(/^wss?:\/\//, "").split("/")[0].split(":")[0];
  return host ? `http://${host}:12332` : "";
}

/** The worker's `serverStatus` event. */
export type ServerStatus = {
  state: "off" | "connecting" | "ready" | "unavailable";
  name?: string;
  address?: string;
  /** Round trip of the first request after connecting, in ms. */
  latency?: number;
  error?: string;
};

/** A result's `server` field: how many model calls ran on the server and on this Mac. */
export type RunServer = { name?: string; calls: number; localCalls: number; fallback?: string };

/** Valid settings with a value in every field; "Use an Operator server" alone does nothing. */
export function serverReady(settings: ServerSettings) {
  return settings.enabled && !!settings.addresses.trim() && !!settings.token.trim();
}

/** What the worker gets with `load` and `server`. */
export function serverCommand(settings: ServerSettings) {
  return { enabled: serverReady(settings), addresses: settings.addresses, token: settings.token.trim() };
}

/** The status row's text. */
export function serverStatusText(settings: ServerSettings, status?: ServerStatus) {
  if (!settings.enabled) return "";
  if (!serverReady(settings)) return "Sign in to use the server.";
  if (!status || status.state === "off" || status.state === "connecting") return "Connecting…";
  if (status.state === "ready") {
    const latency = typeof status.latency === "number" ? ` · ${Math.max(1, Math.round(status.latency))} ms` : "";
    return `Connected to ${status.name ?? "the server"}${latency}. Dictation runs there.`;
  }
  return `Not reachable${status.error ? ` (${status.error})` : ""}. Dictation runs on this Mac.`;
}

/** The history tooltip's line: where the dictation's models ran. */
export function serverLine(server: RunServer) {
  const name = server.name ?? "the server";
  const total = server.calls + server.localCalls;
  if (!total) return "";
  if (!server.localCalls) return `Models on ${name}`;
  const why = server.fallback ? ` (${server.fallback})` : "";
  if (!server.calls) return `Models on this Mac: ${name} unavailable${why}`;
  return `Models on ${name}, ${server.localCalls} of ${total} calls on this Mac${why}`;
}

/** The worker's `serverTest` event (whisper/…/Server/ServerTest.swift): each address on a
 *  connection of its own, then one GPU call on the first that works. `error: "off"`: no address. */
export type ServerTestResult = {
  addresses: { address: string; ok?: boolean; error?: string; server?: string; version?: string; client?: string; user?: string; roundTrip?: number }[];
  gpu?: { ok?: boolean; error?: string; address?: string; call?: string; total?: number; gpu?: number };
  error?: string;
};
export type ServerTestRow = { title: string; detail: string; tone: "success" | "failed" | "neutral" };

const ms = (value: number) => `${Math.max(1, Math.round(value))} ms`;
const capital = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);
const sentence = (text: string) => capital(text) + (/[.)]$/.test(text) ? "" : ".");
const shortAddress = (address: string) => address.replace(/^ws:\/\//, "");

/** Settings → Operator server → Test connection: a row per address, the GPU call, and where dictation
 *  runs now (the live connection, and where the last dictation's models ran). */
export function serverTestRows(result: ServerTestResult, settings: ServerSettings, status?: ServerStatus, last?: RunServer): ServerTestRow[] {
  if (result.error) return [{ title: "Test", detail: result.error === "off" ? "No server address to test." : sentence(result.error), tone: "failed" }];
  const rows: ServerTestRow[] = result.addresses.map(entry => entry.ok
    ? { title: shortAddress(entry.address), tone: "success",
        detail: `${entry.server ?? "The server"}${entry.version ? ` ${entry.version}` : ""} accepted ${entry.user ? `${entry.user}'s device token` : "this Mac's token"} · ${ms(entry.roundTrip ?? 0)} round trip.` }
    : { title: shortAddress(entry.address), tone: "failed", detail: sentence(entry.error ?? "no answer") });
  const gpu = result.gpu;
  const name = result.addresses.find(entry => entry.ok)?.server ?? "the server";
  rows.push(!gpu
    ? { title: "GPU", tone: "neutral", detail: "Not tested: no address works." }
    : gpu.ok
      ? { title: "GPU", tone: "success", detail: `${capital(gpu.call ?? "a model call")} on ${name}: ${ms(gpu.total ?? 0)}${typeof gpu.gpu === "number" ? `, ${ms(gpu.gpu)} of it on the GPU` : ""}.` }
      : { title: "GPU", tone: "failed", detail: sentence(gpu.error ?? "no answer") });
  rows.push({ title: "Dictation now", ...dictationNow(settings, status, last) });
  return rows;
}

function dictationNow(settings: ServerSettings, status?: ServerStatus, last?: RunServer): Omit<ServerTestRow, "title"> {
  const name = status?.name ?? "the server";
  const lastLine = last && serverLine(last) ? ` Last dictation: ${serverLine(last)}.` : "";
  if (status?.state === "ready") {
    return { tone: "success", detail: `Runs on ${name}. This Mac keeps its models loaded for a fallback.${lastLine}` };
  }
  if (!status || status.state === "off" || status.state === "connecting") return { tone: "neutral", detail: `Runs on this Mac while it connects.${lastLine}` };
  return { tone: "neutral", detail: `Runs on this Mac: ${name} is not reachable${status.error ? ` (${status.error})` : ""}.${lastLine}` };
}
