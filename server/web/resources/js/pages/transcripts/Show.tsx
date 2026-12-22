import { Head, Link } from "@inertiajs/react";
import { ArrowLeft } from "lucide-react";
import { index } from "@/actions/App/Http/Controllers/TranscriptsController";
import { PageHeader } from "@/components/page-header";
import { createdAt, seconds, type Transcript } from "@/lib/transcripts";

type Props = { transcript: Transcript & { text: string; applicationId: string | null } };

export default function TranscriptShow({ transcript }: Props) {
    const stats = [
        ["Created (UTC)", createdAt(transcript.createdAt)],
        ["Device", transcript.device],
        [
            "Application",
            transcript.application ??
                (transcript.platform === "ios" ? "Operator for iPhone" : "Not recorded"),
        ],
        ["Audio length", seconds(transcript.audioSeconds)],
        ["Transcription time", seconds(transcript.transcriptionSeconds)],
        ["Language", transcript.language ?? "Not recorded"],
        ["Words", transcript.words.toLocaleString("en")],
    ];
    return (
        <>
            <Head title="Transcript" />
            <div className="px-4 pt-5 sm:px-6 lg:px-8">
                <Link
                    href={index()}
                    className="inline-flex items-center gap-2 text-sm text-muted-foreground hover:text-foreground"
                >
                    <ArrowLeft className="size-4" />
                    All transcripts
                </Link>
            </div>
            <PageHeader title="Transcript" />
            <div className="grid gap-6 px-4 py-6 sm:px-6 lg:grid-cols-3 lg:px-8">
                <section aria-label="Transcript text" className="min-w-0 lg:col-span-2">
                    <p
                        className="text-base leading-relaxed whitespace-pre-wrap break-words"
                        data-test="transcript-text"
                    >
                        {transcript.text}
                    </p>
                </section>
                <aside className="self-start">
                    <h2 className="mb-4 font-medium">Details</h2>
                    <dl className="space-y-4">
                        {stats.map(([label, value]) => (
                            <div key={label}>
                                <dt className="text-xs text-muted-foreground">{label}</dt>
                                <dd className="mt-1 break-words text-sm">{value}</dd>
                            </div>
                        ))}
                    </dl>
                </aside>
            </div>
        </>
    );
}
