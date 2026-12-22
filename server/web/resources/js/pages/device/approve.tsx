import { Form, Head, router } from "@inertiajs/react";
import { useEffect, useState } from "react";
import { approve, deny, show } from "@/actions/App/Http/Controllers/DeviceApprovalController";
import { destroy as signOut } from "@/actions/App/Http/Controllers/DevicesController";
import AuthSimpleLayout from "@/components/auth-simple-layout";
import { DeviceRow } from "@/components/devices/device-row";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { platformLabels, type Device } from "@/lib/devices";
import { toastFirstFormError } from "@/lib/form-errors";
import { cn } from "@/lib/utils";

type Props = {
    code: string;
    request: {
        code: string;
        name: string;
        platform: string;
        open: boolean;
        approved: boolean;
    } | null;
    teams: { id: number; name: string; isPersonal: boolean }[];
    currentTeamId: number | null;
    devices: Device[];
    limit: number;
};

/** /device: approve a device's sign-in (choose the team) or deny it; at the limit, sign one out first. */
export default function ApproveDevice({
    code,
    request,
    teams,
    currentTeamId,
    devices,
    limit,
}: Props) {
    const [teamId, setTeamId] = useState(currentTeamId ?? teams[0]?.id);
    const now = Math.floor(Date.now() / 1000);
    const full = devices.length >= limit;

    // If the sheet is still open after an iPhone is approved (a reload of this page), close it.
    useEffect(() => {
        if (request?.approved && request.platform === "ios") {
            window.location.assign("operator://signin");
        }
    }, [request]);

    if (request === null) {
        return (
            <AuthSimpleLayout
                title="Sign in a device"
                description="Enter the code your device shows."
            >
                <Head title="Sign in a device" />
                <Form {...show.form()} className="grid gap-4">
                    <div className="grid gap-1.5">
                        <Label htmlFor="code">Code</Label>
                        <Input
                            id="code"
                            name="code"
                            defaultValue={code}
                            placeholder="ABCD-EFGH"
                            autoFocus
                            required
                        />
                        {code !== "" && (
                            <p className="text-sm text-destructive">
                                No sign-in request with this code.
                            </p>
                        )}
                    </div>
                    <Button type="submit" className="w-full">
                        Continue
                    </Button>
                </Form>
            </AuthSimpleLayout>
        );
    }

    if (!request.open) {
        return (
            <AuthSimpleLayout
                title={
                    request.approved
                        ? `${request.name} is signed in`
                        : "This sign-in request is closed"
                }
                description={
                    request.approved
                        ? "You can return to the app."
                        : "Start the sign-in again on the device."
                }
            >
                <Head title="Sign in a device" />
            </AuthSimpleLayout>
        );
    }

    return (
        <AuthSimpleLayout
            title={`Sign in ${request.name}?`}
            description={`${platformLabels[request.platform] ?? request.platform} · code ${request.code}. Only approve a device you are using.`}
        >
            <Head title="Sign in a device" />
            <div className="grid gap-5">
                {teams.length > 1 && (
                    <div className="grid gap-1.5">
                        <Label>Team</Label>
                        <div className="grid gap-1.5" role="radiogroup" aria-label="Team">
                            {teams.map((team) => (
                                <button
                                    key={team.id}
                                    type="button"
                                    role="radio"
                                    aria-checked={teamId === team.id}
                                    onClick={() => setTeamId(team.id)}
                                    className={cn(
                                        "flex items-center justify-between rounded-lg border border-border px-3 py-2 text-left text-sm",
                                        teamId === team.id &&
                                            "border-foreground bg-muted font-medium",
                                    )}
                                >
                                    {team.name}
                                    {team.isPersonal && (
                                        <span className="text-xs text-muted-foreground">
                                            Personal
                                        </span>
                                    )}
                                </button>
                            ))}
                        </div>
                    </div>
                )}

                {full && (
                    <div className="grid gap-2">
                        <p className="text-sm text-muted-foreground">
                            You have {limit} devices. Sign one out first, or sign this device in to
                            a team where it is already signed in.
                        </p>
                        <div className="overflow-hidden rounded-xl border border-border bg-background">
                            {devices.map((device) => (
                                <DeviceRow
                                    key={device.id}
                                    device={device}
                                    now={now}
                                    action={
                                        <Button
                                            variant="outline"
                                            size="sm"
                                            onClick={() =>
                                                router.delete(signOut.url(device.id), {
                                                    preserveScroll: true,
                                                })
                                            }
                                        >
                                            Sign out
                                        </Button>
                                    }
                                />
                            ))}
                        </div>
                    </div>
                )}

                <div className="grid gap-2">
                    <Button
                        className="w-full"
                        data-test="approve-device"
                        onClick={() =>
                            router.post(
                                approve.url(request.code),
                                { team_id: teamId },
                                { preserveScroll: true, onError: toastFirstFormError },
                            )
                        }
                    >
                        Sign in
                    </Button>
                    <Button
                        variant="outline"
                        className="w-full"
                        onClick={() => router.post(deny.url(request.code))}
                    >
                        Deny
                    </Button>
                </div>
            </div>
        </AuthSimpleLayout>
    );
}
