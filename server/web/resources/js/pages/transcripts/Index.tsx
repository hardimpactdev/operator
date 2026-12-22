import { Head, Link } from "@inertiajs/react";
import { FileText, Laptop, MonitorSmartphone, Smartphone } from "lucide-react";
import { index, show } from "@/actions/App/Http/Controllers/TranscriptsController";
import { bodyCell, headCell, tableHead, tableRow } from "@/components/operator/table";
import { PageHeader } from "@/components/page-header";
import { createdAt, seconds, type Transcript } from "@/lib/transcripts";

type Props = {
    transcripts: {
        data: Transcript[];
        total: number;
        current_page: number;
        last_page: number;
    };
};
const icons = { mac: Laptop, ios: Smartphone, other: MonitorSmartphone };

export default function TranscriptsIndex({ transcripts }: Props) {
    return (
        <>
            <Head title="Transcripts" />
            <PageHeader
                title="Transcripts"
                description="Your transcripts from Operator on Mac and iPhone."
            />
            <div className="mt-6 border-t border-border">
                {transcripts.data.length === 0 ? (
                    <div className="flex flex-col items-center gap-2 px-6 py-16 text-center">
                        <FileText className="mb-2 size-6 text-muted-foreground" />
                        <h2 className="font-medium">No transcripts yet</h2>
                        <p className="max-w-sm text-sm text-muted-foreground">
                            Transcripts appear here when you record with a device signed in to this
                            server.
                        </p>
                    </div>
                ) : (
                    <div className="overflow-x-auto">
                        <table className="w-full text-sm">
                            <thead className={tableHead}>
                                <tr>
                                    <th className={headCell("page")}>Transcript</th>
                                    <th className={headCell("page")}>Device</th>
                                    <th className={headCell("page")}>Application</th>
                                    <th className={headCell("page")}>Created (UTC)</th>
                                    <th className={headCell("page", "text-right")}>Audio</th>
                                    <th className={headCell("page", "text-right")}>Words</th>
                                </tr>
                            </thead>
                            <tbody>
                                {transcripts.data.map((transcript) => {
                                    const Icon =
                                        icons[transcript.platform as keyof typeof icons] ??
                                        MonitorSmartphone;
                                    return (
                                        <tr key={transcript.id} className={tableRow}>
                                            <td className={bodyCell("page")}>
                                                <Link
                                                    href={show(transcript.id)}
                                                    className="block max-w-md truncate py-3 font-medium hover:underline focus-visible:underline"
                                                    data-test={`transcript-${transcript.id}`}
                                                >
                                                    {transcript.preview}
                                                </Link>
                                            </td>
                                            <td className={bodyCell("page")}>
                                                <span className="flex items-center gap-2">
                                                    <Icon className="size-4 text-muted-foreground" />
                                                    {transcript.device}
                                                </span>
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-muted-foreground",
                                                )}
                                            >
                                                {transcript.application ??
                                                    (transcript.platform === "ios"
                                                        ? "Operator for iPhone"
                                                        : "Not recorded")}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-muted-foreground",
                                                )}
                                            >
                                                <time dateTime={transcript.createdAt}>
                                                    {createdAt(transcript.createdAt)}
                                                </time>
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {seconds(transcript.audioSeconds)}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {transcript.words.toLocaleString("en")}
                                            </td>
                                        </tr>
                                    );
                                })}
                            </tbody>
                        </table>
                    </div>
                )}
            </div>
            {transcripts.total > 0 && (
                <nav
                    aria-label="Transcript pages"
                    className="flex items-center justify-between gap-4 border-t border-border px-4 py-4 text-sm sm:px-6 lg:px-8"
                >
                    <p className="text-muted-foreground">
                        {transcripts.total.toLocaleString("en")}{" "}
                        {transcripts.total === 1 ? "transcript" : "transcripts"} · Page{" "}
                        {transcripts.current_page} of {transcripts.last_page}
                    </p>
                    <div className="flex gap-4">
                        {transcripts.current_page > 1 && (
                            <Link
                                href={index({ query: { page: transcripts.current_page - 1 } })}
                                className="hover:underline"
                            >
                                Previous
                            </Link>
                        )}
                        {transcripts.current_page < transcripts.last_page && (
                            <Link
                                href={index({ query: { page: transcripts.current_page + 1 } })}
                                className="hover:underline"
                            >
                                Next
                            </Link>
                        )}
                    </div>
                </nav>
            )}
        </>
    );
}
