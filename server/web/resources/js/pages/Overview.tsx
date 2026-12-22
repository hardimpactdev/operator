import { Head, Link } from "@inertiajs/react";
import { edit as teamSettings } from "@/actions/App/Http/Controllers/Settings/TeamController";
import { index as devicesIndex } from "@/actions/App/Http/Controllers/DevicesController";
import {
    index as transcriptsIndex,
    show as transcriptShow,
} from "@/actions/App/Http/Controllers/TranscriptsController";
import { bodyCell, headCell, tableHead, tableRow } from "@/components/operator/table";
import { platformLabels, type Device } from "@/lib/devices";
import { ago, duration } from "@/lib/operator";
import { createdAt, seconds, type Transcript } from "@/lib/transcripts";
import { PageHeader } from "@/components/page-header";
import { Button } from "@/components/ui/button";

type Props = {
    stats: { devices: number; transcripts: number };
    transcripts: Transcript[];
    devices: Device[];
    now: number;
    team: {
        name: string;
        isPersonal: boolean;
        members: number;
        pendingInvitations: number;
        role: string | null;
    };
};

function Stat({ label, value, note }: { label: string; value: string; note?: string }) {
    return (
        <div className="min-w-0 p-4">
            <p className="text-xs text-muted-foreground">{label}</p>
            <p className="mt-1.5 text-[22px] leading-tight font-semibold tabular-nums">{value}</p>
            {note && <p className="mt-0.5 text-[12.5px] text-muted-foreground">{note}</p>}
        </div>
    );
}

function Panel({
    title,
    href,
    children,
}: {
    title: string;
    href: string;
    children: React.ReactNode;
}) {
    return (
        <section className="overflow-hidden rounded-xl border border-border bg-card">
            <div className="flex items-center justify-between gap-4 border-b border-border px-4 py-3">
                <h2 className="text-sm font-semibold">{title}</h2>
                <Link
                    href={href}
                    className="text-xs text-muted-foreground hover:text-foreground"
                    aria-label={`View all ${title.toLowerCase()}`}
                    data-test={`view-all-${title.toLowerCase().replaceAll(" ", "-")}`}
                >
                    View all
                </Link>
            </div>
            {children}
        </section>
    );
}

/** Personal Operator activity and the current team at a glance. */
export default function Overview({ team, stats, transcripts, devices, now }: Props) {
    return (
        <>
            <Head title="Overview" />
            <PageHeader
                title={team.name}
                description={
                    team.role ? `You are ${team.role.toLowerCase()} of this team.` : undefined
                }
                actions={
                    <Button
                        variant="outline"
                        nativeButton={false}
                        render={<Link href={teamSettings.url()} />}
                    >
                        Team settings
                    </Button>
                }
            />
            <div className="space-y-5 px-4 pt-5 pb-8 sm:px-6 lg:px-8">
                <div className="grid divide-y divide-border overflow-hidden rounded-xl border border-border bg-card sm:grid-cols-5 sm:divide-x sm:divide-y-0">
                    <Stat
                        label="Devices"
                        value={stats.devices.toLocaleString("en")}
                        note="signed in"
                    />
                    <Stat
                        label="Transcripts"
                        value={stats.transcripts.toLocaleString("en")}
                        note="in your history"
                    />
                    <Stat label="Members" value={String(team.members)} />
                    <Stat
                        label="Pending invitations"
                        value={String(team.pendingInvitations)}
                        note={team.pendingInvitations > 0 ? "Valid for 7 days" : undefined}
                    />
                    <Stat label="Your role" value={team.role ?? "–"} />
                </div>
                <Panel title="Latest transcripts" href={transcriptsIndex.url()}>
                    {transcripts.length === 0 ? (
                        <p className="px-4 py-6 text-sm text-muted-foreground">
                            No transcripts yet. Record with a device signed in to this server to
                            start your history.
                        </p>
                    ) : (
                        <div className="overflow-x-auto">
                            <table className="w-full text-sm">
                                <thead className={tableHead}>
                                    <tr>
                                        <th className={headCell("card")}>Transcript</th>
                                        <th className={headCell("card")}>Device</th>
                                        <th className={headCell("card")}>Created (UTC)</th>
                                        <th className={headCell("card", "text-right")}>Audio</th>
                                        <th className={headCell("card", "text-right")}>Words</th>
                                    </tr>
                                </thead>
                                <tbody>
                                    {transcripts.map((transcript) => (
                                        <tr key={transcript.id} className={tableRow}>
                                            <td className={bodyCell("card")}>
                                                <Link
                                                    href={transcriptShow(transcript.id)}
                                                    data-test={`transcript-${transcript.id}`}
                                                    className="block max-w-md truncate py-3 font-medium hover:underline focus-visible:underline"
                                                >
                                                    {transcript.preview}
                                                </Link>
                                            </td>
                                            <td className={bodyCell("card")}>
                                                {transcript.device}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "card",
                                                    "text-muted-foreground",
                                                )}
                                            >
                                                <time dateTime={transcript.createdAt}>
                                                    {createdAt(transcript.createdAt)}
                                                </time>
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "card",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {seconds(transcript.audioSeconds)}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "card",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {transcript.words.toLocaleString("en")}
                                            </td>
                                        </tr>
                                    ))}
                                </tbody>
                            </table>
                        </div>
                    )}
                </Panel>
                <Panel title="Devices" href={devicesIndex.url()}>
                    {devices.length === 0 ? (
                        <p className="px-4 py-6 text-sm text-muted-foreground">
                            No devices signed in. Sign in from Operator on your Mac or iPhone.
                        </p>
                    ) : (
                        <div className="overflow-x-auto">
                            <table className="w-full text-sm">
                                <thead className={tableHead}>
                                    <tr>
                                        <th className={headCell("card")}>Device</th>
                                        <th className={headCell("card")}>Team</th>
                                        <th className={headCell("card")}>Last used</th>
                                        <th className={headCell("card", "text-right")}>
                                            Dictations
                                        </th>
                                        <th className={headCell("card", "text-right")}>Spoken</th>
                                    </tr>
                                </thead>
                                <tbody>
                                    {devices.map((device) => (
                                        <tr key={device.id} className={tableRow}>
                                            <td className={bodyCell("card")}>
                                                <p className="font-medium">{device.name}</p>
                                                <p className="text-xs text-muted-foreground">
                                                    {platformLabels[device.platform] ?? "Other"}
                                                </p>
                                            </td>
                                            <td className={bodyCell("card")}>{device.team}</td>
                                            <td className={bodyCell("card")}>
                                                {ago(device.lastUsedAt, now)}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "card",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {device.dictations.toLocaleString("en")}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "card",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {duration(device.audioSeconds)}
                                            </td>
                                        </tr>
                                    ))}
                                </tbody>
                            </table>
                        </div>
                    )}
                </Panel>
            </div>
        </>
    );
}
