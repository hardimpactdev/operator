import { CopyButton } from "@/components/operator/copy-button";
import type { Addresses as AddressList } from "@/lib/operator";

/** Where apps connect; only the addresses this server is configured to show. */
export function Addresses({ addresses }: { addresses: AddressList }) {
    const rows = [
        ["Operator (Mac)", addresses.operator],
        ["Diction app, streaming", addresses.diction_gateway],
        ["OpenAI-compatible API", addresses.openai],
    ].filter((row): row is [string, string] => Boolean(row[1]));

    if (rows.length === 0) return null;

    return (
        <div className="grid gap-3 md:grid-cols-3">
            {rows.map(([label, value]) => (
                <div key={label} className="rounded-xl border border-border bg-card px-4 py-3">
                    <p className="text-xs text-muted-foreground">{label}</p>
                    <div className="mt-1 flex items-center justify-between gap-2 font-mono text-sm">
                        <span className="truncate">{value}</span>
                        <CopyButton value={value} />
                    </div>
                </div>
            ))}
        </div>
    );
}
