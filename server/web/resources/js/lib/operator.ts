/** The Operator server's engine as the admin API shows it (server/engine/operator_server/admin_api.py). */
export type ClientKind = "operator" | "diction" | "gateway" | "other";

export type Client = {
    id: string;
    name: string;
    kind: ClientKind;
    token_hint: string;
    created_at: number;
    last_seen_at: number | null;
    revoked_at: number | null;
    environment: boolean;
    live_connections: number;
    usage: {
        connections: number;
        requests: number;
        audio_seconds: number;
        last_address: string | null;
        days: Record<string, { requests: number; audio_seconds: number }>;
    };
};

export type EngineStatus = {
    server: string;
    version: string;
    protocol: number;
    uptime_seconds: number;
    models: { speech: string; detector: string; decisions: string[] };
    gpu: { name: string; total: number; free: number; allocated: number; reserved: number } | null;
    connections: number;
    clients: number;
    active_clients: number;
    today: { day: string; requests: number; audio_seconds: number };
    /** Engines before 2026-10-03 do not report it. */
    performance?: { window_seconds: number; calls: CallStats[] };
    /** The model precision (engine settings.py); engines before 2026-10-04 do not report it. */
    weights?: Weights | null;
};

export type WeightMode = "auto" | "bf16" | "int8";
export type Weights = {
    mode: WeightMode;
    active: "bf16" | "int8";
    reason: string;
    fixed: boolean;
    card_gb: number;
};

/** What Auto loads on a card (engine settings.py: 16-bit from 20 GB). */
export function autoWeights(cardGb: number): "bf16" | "int8" {
    return cardGb >= 20 ? "bf16" : "int8";
}

/** One kind of model call in the engine's recent window; times in milliseconds. */
export type CallStats = {
    kind: string;
    calls: number;
    errors: number;
    wait_ms: Spread | null;
    run_ms: Spread | null;
};

export type Spread = { p50: number; p95: number };

export const callLabels: Record<string, string> = {
    transcribe: "Transcription",
    detect: "Language detection",
    transcribe_auto: "Transcription for other apps (Diction)",
    decide: "Dictionary decision",
    add_prefix: "Dictionary prompt setup",
};

export function milliseconds(value: number): string {
    return value < 10 ? `${value.toFixed(1)} ms` : `${Math.round(value).toLocaleString("en")} ms`;
}

export type Addresses = {
    operator: string | null;
    openai: string | null;
    diction_gateway: string | null;
};

export type NewToken = { token: string; client: Client; rotated: boolean };

export const kindLabels: Record<ClientKind, string> = {
    operator: "Operator",
    diction: "Diction",
    gateway: "Gateway",
    other: "Other",
};

export const modelNames: Record<string, string> = {
    "cohere-transcribe": "Cohere Transcribe",
    "whisper-turbo": "Whisper Turbo",
    "qwen35-4b": "Qwen3.5 4B",
    "qwen35-9b": "Qwen3.5 9B",
};

/** "3 h 12 min", "8 min", "40 s". */
export function duration(seconds: number): string {
    if (seconds < 60) return `${Math.round(seconds)} s`;
    const minutes = Math.round(seconds / 60);
    if (minutes < 60) return `${minutes} min`;
    return `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

/** "just now", "5 min ago", "2 h ago", "3 days ago". `now` comes from the caller (SSR-safe). */
export function ago(timestamp: number, now: number): string {
    const seconds = Math.max(0, now - timestamp);
    if (seconds < 60) return "just now";
    if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
    if (seconds < 86400) return `${Math.floor(seconds / 3600)} h ago`;
    const days = Math.floor(seconds / 86400);
    return days === 1 ? "yesterday" : `${days} days ago`;
}

export function gigabytes(bytes: number): string {
    return (bytes / 1024 ** 3).toFixed(1);
}

/** The address an app of this kind should use, if the server shows one. */
export function addressFor(
    kind: ClientKind,
    addresses: Addresses,
): { label: string; value: string } | null {
    if (kind === "operator" && addresses.operator)
        return { label: "Server address in Operator", value: addresses.operator };
    if (kind === "diction") {
        if (addresses.diction_gateway)
            return {
                label: "Use in Diction (Self-Hosted, streaming)",
                value: addresses.diction_gateway,
            };
        if (addresses.openai)
            return { label: "Use in Diction (Self-Hosted)", value: addresses.openai };
    }
    if (kind === "gateway" && addresses.openai)
        return { label: "Backend URL (CUSTOM_BACKEND_URL)", value: addresses.openai };
    if (kind === "other" && addresses.openai)
        return { label: "OpenAI-compatible API", value: addresses.openai };
    return null;
}
