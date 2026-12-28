import { Head, router } from "@inertiajs/react";
import { Laptop, MonitorSmartphone, Plus, Smartphone } from "lucide-react";
import { useState } from "react";
import { AddDeviceDialog, type Pairing } from "@/components/devices/add-device-dialog";
import { destroy } from "@/actions/App/Http/Controllers/DevicesController";
import { bodyCell, headCell, tableHead, tableRow } from "@/components/operator/table";
import { PageHeader } from "@/components/page-header";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
} from "@/components/ui/dialog";
import { platformLabels, type Device } from "@/lib/devices";
import { ago, duration } from "@/lib/operator";
import { cn } from "@/lib/utils";

type Props = {
    pairing: Pairing | null;
    devices: Device[];
    stats: {
        signedIn: number;
        limit: number;
        audioSeconds: number;
        dictations: number;
        mostUsed: { name: string; audioSeconds: number } | null;
    };
    idleDays: number;
    now: number;
};

const icons = { mac: Laptop, ios: Smartphone, other: MonitorSmartphone } as const;

function Stat({ label, value, note }: { label: string; value: string; note?: string }) {
    return (
        <div className="rounded-xl border border-border bg-card p-4">
            <p className="text-xs text-muted-foreground">{label}</p>
            <p className="mt-1.5 truncate text-[22px] leading-tight font-semibold tabular-nums">
                {value}
            </p>
            {note && <p className="mt-0.5 truncate text-[12.5px] text-muted-foreground">{note}</p>}
        </div>
    );
}

/** Devices: statistics on top, then every device you signed in with and how much it dictated. */
export default function DevicesIndex({ devices, stats, idleDays, now, pairing }: Props) {
    const [adding, setAdding] = useState(pairing !== null);
    const [signingOut, setSigningOut] = useState<Device | null>(null);
    const share = (seconds: number) =>
        stats.audioSeconds > 0
            ? `${Math.round((seconds / stats.audioSeconds) * 100)}% of all speech`
            : undefined;

    return (
        <>
            <Head title="Devices" />
            <PageHeader
                title="Paired devices"
                actions={
                    <Button onClick={() => setAdding(true)} data-test="add-device">
                        <Plus /> Add device
                    </Button>
                }
                description={`The Operator apps signed in to your account, and how much you dictated on each. One unused for ${idleDays} days is signed out. Browsers are in Settings, under Security.`}
            />

            <div className="grid gap-3 px-4 pt-5 sm:grid-cols-2 sm:px-6 lg:grid-cols-4 lg:px-8">
                <Stat
                    label="Signed in"
                    value={`${stats.signedIn} of ${stats.limit}`}
                    note="devices"
                />
                <Stat label="Spoken" value={duration(stats.audioSeconds)} note="on all devices" />
                <Stat
                    label="Dictations"
                    value={stats.dictations.toLocaleString("en")}
                    note="on all devices"
                />
                <Stat
                    label="Most used"
                    value={stats.mostUsed?.name ?? "–"}
                    note={stats.mostUsed ? share(stats.mostUsed.audioSeconds) : "No dictations yet"}
                />
            </div>

            <div className="mt-6 border-t border-border">
                {devices.length === 0 ? (
                    <p className="px-4 py-6 text-sm text-muted-foreground sm:px-6 lg:px-8">
                        No devices yet. Sign in from Operator on your Mac or iPhone.
                    </p>
                ) : (
                    <div className="overflow-x-auto">
                        <table className="w-full text-sm">
                            <thead className={tableHead}>
                                <tr>
                                    <th className={headCell("page")}>Device</th>
                                    <th className={headCell("page")}>Team</th>
                                    <th className={headCell("page")}>Status</th>
                                    <th className={headCell("page")}>Last used</th>
                                    <th className={headCell("page", "text-right")}>Dictations</th>
                                    <th className={headCell("page", "text-right")}>Spoken</th>
                                    <th className={headCell("page", "text-right")}>Share</th>
                                    <th className={headCell("page", "w-24")} />
                                </tr>
                            </thead>
                            <tbody>
                                {devices.map((device) => {
                                    const Icon =
                                        icons[device.platform as keyof typeof icons] ??
                                        MonitorSmartphone;

                                    return (
                                        <tr
                                            key={device.id}
                                            className={cn(
                                                tableRow,
                                                device.signedOut && "text-muted-foreground",
                                            )}
                                        >
                                            <td className={bodyCell("page")}>
                                                <span className="flex items-center gap-2.5">
                                                    <Icon className="size-4 shrink-0 text-muted-foreground" />
                                                    <span className="font-medium">
                                                        {device.name}
                                                    </span>
                                                    <span className="text-muted-foreground">
                                                        {platformLabels[device.platform] ??
                                                            device.platform}
                                                    </span>
                                                </span>
                                            </td>
                                            <td className={bodyCell("page")}>{device.team}</td>
                                            <td className={bodyCell("page")}>
                                                <span className="inline-flex items-center gap-1.5">
                                                    <span
                                                        className={cn(
                                                            "size-1.5 rounded-full",
                                                            device.signedOut
                                                                ? "bg-muted-foreground/50"
                                                                : "bg-success",
                                                        )}
                                                    />
                                                    {device.signedOut ? "Signed out" : "Signed in"}
                                                </span>
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-muted-foreground",
                                                )}
                                            >
                                                {device.lastUsedAt
                                                    ? ago(device.lastUsedAt, now)
                                                    : "–"}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {device.dictations.toLocaleString("en")}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-right tabular-nums",
                                                )}
                                            >
                                                {duration(device.audioSeconds)}
                                            </td>
                                            <td
                                                className={bodyCell(
                                                    "page",
                                                    "text-right text-muted-foreground tabular-nums",
                                                )}
                                            >
                                                {stats.audioSeconds > 0
                                                    ? `${Math.round((device.audioSeconds / stats.audioSeconds) * 100)}%`
                                                    : "–"}
                                            </td>
                                            <td className={bodyCell("page", "text-right")}>
                                                {!device.signedOut && (
                                                    <Button
                                                        variant="outline"
                                                        size="sm"
                                                        onClick={() => setSigningOut(device)}
                                                    >
                                                        Sign out
                                                    </Button>
                                                )}
                                            </td>
                                        </tr>
                                    );
                                })}
                            </tbody>
                        </table>
                    </div>
                )}
            </div>

            <AddDeviceDialog open={adding} onOpenChange={setAdding} pairing={pairing} />

            <Dialog
                open={signingOut !== null}
                onOpenChange={(open) => !open && setSigningOut(null)}
            >
                <DialogContent className="sm:max-w-md">
                    <DialogTitle>Sign out {signingOut?.name}?</DialogTitle>
                    <DialogDescription>
                        It stops working with the server at once and uses its local models. Its
                        usage stays here. Sign in again in Operator.
                    </DialogDescription>
                    <DialogFooter className="gap-2">
                        <DialogClose render={<Button variant="outline" />}>Cancel</DialogClose>
                        <Button
                            variant="destructive"
                            data-test="confirm-sign-out"
                            onClick={() =>
                                signingOut &&
                                router.delete(destroy.url(signingOut.id), {
                                    preserveScroll: true,
                                    onFinish: () => setSigningOut(null),
                                })
                            }
                        >
                            Sign out
                        </Button>
                    </DialogFooter>
                </DialogContent>
            </Dialog>
        </>
    );
}
