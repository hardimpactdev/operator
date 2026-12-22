import { Head, Link } from "@inertiajs/react";
import { useState } from "react";
import { index as devicesIndex } from "@/actions/App/Http/Controllers/DevicesController";
import { AddDeviceDialog } from "@/components/devices/add-device-dialog";
import { bodyCell, headCell, tableHead, tableRow } from "@/components/operator/table";
import { platformLabels, type Device } from "@/lib/devices";
import { Plus } from "lucide-react";
import { Addresses } from "@/components/operator/addresses";
import { EngineError } from "@/components/operator/engine-error";
import { PerformanceTable } from "@/components/operator/performance-table";
import { PrecisionPanel } from "@/components/operator/precision-panel";
import { PageHeader } from "@/components/page-header";
import { Button } from "@/components/ui/button";
import {
    ago,
    duration,
    gigabytes,
    modelNames,
    type Addresses as AddressList,
    type EngineStatus,
} from "@/lib/operator";

type Props = {
    status: EngineStatus | null;
    devices: Device[];
    addresses: AddressList;
    engineError: string | null;
    now: number;
};

function Stat({ label, children }: { label: string; children: React.ReactNode }) {
    return (
        <div className="rounded-xl border border-border bg-card p-4">
            <p className="text-xs text-muted-foreground">{label}</p>
            <div className="mt-1.5">{children}</div>
        </div>
    );
}

/** A card with a 13 px title row and flush content (Hauzer's dashboard cards). */
function Panel({
    title,
    action,
    children,
}: {
    title: string;
    action?: React.ReactNode;
    children: React.ReactNode;
}) {
    return (
        <section className="overflow-hidden rounded-xl border border-border bg-card">
            <div className="flex items-center justify-between gap-4 border-b border-border px-4 py-3">
                <h2 className="text-[13px] font-semibold">{title}</h2>
                {action}
            </div>
            {children}
        </section>
    );
}

export default function Dashboard({ status, devices, addresses, engineError, now }: Props) {
    const [addingDevice, setAddingDevice] = useState(false);
    const gpu = status?.gpu;
    const used = gpu ? gpu.total - gpu.free : 0;
    const roles: [string, string][] = status
        ? [
              [status.models.speech, "speech"],
              [status.models.detector, "language"],
              ...status.models.decisions.map((m): [string, string] => [m, "Dictionary"]),
          ]
        : [];

    return (
        <>
            <Head title="Server" />
            <PageHeader
                title="Server"
                description={
                    status ? (
                        <span className="inline-flex flex-wrap items-center gap-x-1.5 gap-y-1">
                            <span>{status.server}</span>
                            <span>·</span>
                            <span className="inline-flex items-center gap-1 text-success">
                                <span className="size-1.5 rounded-full bg-current" /> Online
                            </span>
                            <span>·</span>
                            <span>
                                Up {duration(status.uptime_seconds)} · version {status.version} ·
                                protocol {status.protocol}
                            </span>
                        </span>
                    ) : undefined
                }
                actions={
                    <Button data-test="add-device" onClick={() => setAddingDevice(true)}>
                        <Plus /> Add device
                    </Button>
                }
            />
            <div className="space-y-5 px-4 pt-5 pb-8 sm:px-6 lg:px-8">
                <EngineError message={engineError} />

                {status && (
                    <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
                        <Stat label="GPU memory">
                            {gpu ? (
                                <>
                                    <p className="text-[22px] leading-tight font-semibold tabular-nums">
                                        {gigabytes(used)}{" "}
                                        <span className="text-sm font-normal text-muted-foreground">
                                            of {gigabytes(gpu.total)} GB
                                        </span>
                                    </p>
                                    <div className="mt-2 h-1.5 overflow-hidden rounded-full bg-muted">
                                        <div
                                            className="h-full rounded-full bg-primary"
                                            style={{
                                                width: `${Math.round((used / gpu.total) * 100)}%`,
                                            }}
                                        />
                                    </div>
                                    <p className="mt-1.5 text-xs text-muted-foreground">
                                        {gpu.name}
                                    </p>
                                </>
                            ) : (
                                <p className="text-sm text-muted-foreground">No GPU information</p>
                            )}
                        </Stat>
                        <Stat label="Models">
                            <ul className="space-y-1 text-sm">
                                {roles.map(([model, role]) => (
                                    <li key={model} className="flex justify-between gap-2">
                                        <span className="font-medium">
                                            {modelNames[model] ?? model}
                                        </span>
                                        <span className="text-muted-foreground">{role}</span>
                                    </li>
                                ))}
                            </ul>
                        </Stat>
                        <Stat label="Connected now">
                            <p className="text-[22px] leading-tight font-semibold tabular-nums">
                                {status.connections}
                            </p>
                            <p className="mt-0.5 text-[12.5px] text-muted-foreground">
                                {devices.length} of your devices signed in
                            </p>
                        </Stat>
                        <Stat label="Today">
                            <p className="text-[22px] leading-tight font-semibold tabular-nums">
                                {duration(status.today.audio_seconds)}
                            </p>
                            <p className="mt-0.5 text-[12.5px] text-muted-foreground">
                                of audio · {status.today.requests.toLocaleString("en")} requests
                            </p>
                        </Stat>
                    </div>
                )}

                <Panel
                    title="Devices"
                    action={
                        <Link
                            href={devicesIndex.url()}
                            className="text-xs text-muted-foreground hover:text-foreground"
                        >
                            View all
                        </Link>
                    }
                >
                    {devices.length === 0 ? (
                        <p className="px-4 py-6 text-sm text-muted-foreground">
                            No devices signed in. Add a device or sign in from Operator on your Mac
                            or iPhone.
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

                {status?.performance && (
                    <Panel
                        title={`Performance · last ${Math.round(status.performance.window_seconds / 60)} minutes`}
                    >
                        <p className="border-b border-border px-4 py-2.5 text-[13px] text-muted-foreground">
                            The GPU runs one call at a time; queue wait grows when calls overlap.
                        </p>
                        <PerformanceTable
                            calls={status.performance.calls}
                            minutes={Math.round(status.performance.window_seconds / 60)}
                        />
                    </Panel>
                )}

                {status?.weights && (
                    <Panel title="Model precision">
                        <PrecisionPanel weights={status.weights} />
                    </Panel>
                )}

                <Addresses addresses={addresses} />
            </div>
            <AddDeviceDialog open={addingDevice} onOpenChange={setAddingDevice} pairing={null} />
        </>
    );
}
