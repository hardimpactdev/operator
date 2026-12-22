export type Transcript = {
    id: number;
    preview: string;
    device: string;
    platform: string;
    application: string | null;
    language: string | null;
    audioSeconds: number | null;
    transcriptionSeconds: number | null;
    words: number;
    createdAt: string;
};

export function createdAt(value: string): string {
    return new Intl.DateTimeFormat("en-GB", {
        dateStyle: "medium",
        timeStyle: "short",
        timeZone: "UTC",
    }).format(new Date(value));
}

export function seconds(value: number | null): string {
    if (value === null) return "Not recorded";
    return `${value.toLocaleString("en", { maximumFractionDigits: 2 })} s`;
}
