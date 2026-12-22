import { bodyCell, headCell, tableHead, tableRow } from "@/components/operator/table";
import { callLabels, milliseconds, type CallStats, type Spread } from "@/lib/operator";

function SpreadCell({ spread }: { spread: Spread | null }) {
    if (!spread) return <span className="text-muted-foreground">–</span>;
    return (
        <>
            {milliseconds(spread.p50)}
            <span className="text-muted-foreground"> / {milliseconds(spread.p95)}</span>
        </>
    );
}

/** The engine's model calls in its recent window: how long they waited for the GPU and ran on it. */
export function PerformanceTable({ calls, minutes }: { calls: CallStats[]; minutes: number }) {
    if (calls.length === 0) {
        return (
            <p className="px-4 py-6 text-sm text-muted-foreground">
                No model calls in the last {minutes} minutes.
            </p>
        );
    }

    return (
        <div className="overflow-x-auto">
            <table className="w-full text-sm">
                <thead className={tableHead}>
                    <tr>
                        <th className={headCell("card")}>Call</th>
                        <th className={headCell("card", "text-right")}>Calls</th>
                        <th className={headCell("card", "text-right")}>Errors</th>
                        <th className={headCell("card", "text-right")}>
                            Queue wait (median / 95%)
                        </th>
                        <th className={headCell("card", "text-right")}>
                            On the GPU (median / 95%)
                        </th>
                    </tr>
                </thead>
                <tbody>
                    {calls.map((row) => (
                        <tr key={row.kind} className={tableRow}>
                            <td className={bodyCell("card", "font-medium")}>
                                {callLabels[row.kind] ?? row.kind}
                            </td>
                            <td className={bodyCell("card", "text-right tabular-nums")}>
                                {row.calls.toLocaleString("en")}
                            </td>
                            <td
                                className={bodyCell(
                                    "card",
                                    row.errors > 0
                                        ? "text-right text-destructive tabular-nums"
                                        : "text-right text-muted-foreground tabular-nums",
                                )}
                            >
                                {row.errors.toLocaleString("en")}
                            </td>
                            <td className={bodyCell("card", "text-right tabular-nums")}>
                                <SpreadCell spread={row.wait_ms} />
                            </td>
                            <td className={bodyCell("card", "text-right tabular-nums")}>
                                <SpreadCell spread={row.run_ms} />
                            </td>
                        </tr>
                    ))}
                </tbody>
            </table>
        </div>
    );
}
