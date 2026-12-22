import { Laptop, MonitorSmartphone, Smartphone } from "lucide-react";
import type { ReactNode } from "react";
import { ago, duration } from "@/lib/operator";
import { platformLabels, type Device } from "@/lib/devices";
import { cn } from "@/lib/utils";

const icons = { mac: Laptop, ios: Smartphone, other: MonitorSmartphone } as const;

/** One device: icon, name, platform and team, last use; usage and an action on the right. */
export function DeviceRow({
    device,
    now,
    showUsage = false,
    action,
}: {
    device: Device;
    now: number;
    showUsage?: boolean;
    action?: ReactNode;
}) {
    const Icon = icons[device.platform as keyof typeof icons] ?? MonitorSmartphone;

    return (
        <div
            className={cn(
                "flex min-h-[54px] items-center gap-3 border-b border-border px-4 py-2 last:border-b-0",
                device.signedOut && "text-muted-foreground",
            )}
        >
            <Icon className="size-[18px] shrink-0 text-muted-foreground" />
            <div className="grid min-w-0 flex-1 leading-tight">
                <span className="truncate text-sm font-medium">{device.name}</span>
                <span className="truncate text-[12.5px] text-muted-foreground">
                    {platformLabels[device.platform] ?? device.platform} · {device.team} ·{" "}
                    {device.signedOut
                        ? "signed out"
                        : device.lastUsedAt
                          ? `used ${ago(device.lastUsedAt, now)}`
                          : "not used yet"}
                </span>
            </div>
            {showUsage && (
                <div className="text-right text-[12.5px] leading-tight text-muted-foreground tabular-nums">
                    <div className="text-sm text-foreground">{duration(device.audioSeconds)}</div>
                    {device.dictations.toLocaleString("en")} dictations
                </div>
            )}
            {action}
        </div>
    );
}
