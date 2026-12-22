import { Form, Link, router, usePoll } from "@inertiajs/react";
import { QRCodeSVG } from "qrcode.react";
import { useEffect } from "react";
import { store } from "@/actions/App/Http/Controllers/DevicePairingController";
import { index } from "@/actions/App/Http/Controllers/DevicesController";
import { show as enterCode } from "@/actions/App/Http/Controllers/DeviceApprovalController";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";

export type Pairing = {
    name: string | null;
    team: string;
    pairingUrl: string | null;
    expiresAt: number;
    connected: boolean;
};

export function AddDeviceDialog({
    open,
    onOpenChange,
    pairing,
}: {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    pairing: Pairing | null;
}) {
    const { start, stop } = usePoll(
        3000,
        { only: ["pairing", "devices", "stats"] },
        { autoStart: false },
    );
    useEffect(() => {
        if (open && pairing && !pairing.connected) start();
        else stop();
        return stop;
    }, [open, pairing?.connected, pairing !== null, start, stop]);
    const close = (next: boolean) => {
        onOpenChange(next);
        if (!next && pairing)
            router.get(
                index.url(),
                {},
                { preserveScroll: true, preserveState: true, replace: true },
            );
    };

    return (
        <Dialog open={open} onOpenChange={close}>
            <DialogContent className="sm:max-w-md">
                <DialogTitle>Add device</DialogTitle>
                <DialogDescription>
                    {pairing?.connected
                        ? `${pairing.name ?? "Your iPhone"} is connected.`
                        : "Name your iPhone, then scan the QR code to connect it to Operator."}
                </DialogDescription>
                {pairing?.connected ? (
                    <DialogFooter>
                        <DialogClose render={<Button />}>Done</DialogClose>
                    </DialogFooter>
                ) : (
                    <>
                        <Form
                            {...store.form()}
                            options={{ preserveScroll: true }}
                            className="grid gap-4"
                        >
                            {({ processing, errors }) => (
                                <>
                                    <div className="grid gap-2">
                                        <Label htmlFor="device-name">Device name</Label>
                                        <Input
                                            id="device-name"
                                            name="name"
                                            defaultValue={pairing?.name ?? ""}
                                            placeholder="My iPhone"
                                            autoFocus
                                            required
                                            maxLength={80}
                                        />
                                        <InputError message={errors.name} />
                                    </div>
                                    <Button type="submit" disabled={processing}>
                                        {pairing ? "Generate a new QR code" : "Generate QR code"}
                                    </Button>
                                </>
                            )}
                        </Form>
                        {pairing?.pairingUrl ? (
                            <div className="grid justify-items-center gap-3">
                                <div className="rounded-lg bg-white p-3">
                                    <QRCodeSVG
                                        value={pairing.pairingUrl}
                                        size={240}
                                        marginSize={4}
                                        level="M"
                                        aria-label="Device pairing QR code"
                                    />
                                </div>
                                <p className="text-center text-sm text-muted-foreground">
                                    Scan this QR code with your iPhone camera, then tap Open
                                    Operator and confirm the server. Connects to {pairing.team}.
                                    Expires in 10 minutes and works once.
                                </p>
                            </div>
                        ) : pairing ? (
                            <p className="text-sm text-muted-foreground">
                                This QR code expired. Generate a new one to connect your iPhone.
                            </p>
                        ) : null}
                        <Link
                            className="text-sm text-muted-foreground underline"
                            href={enterCode.url()}
                        >
                            Enter a code from a device instead
                        </Link>
                        <DialogFooter>
                            <DialogClose render={<Button variant="outline" />}>Cancel</DialogClose>
                        </DialogFooter>
                    </>
                )}
            </DialogContent>
        </Dialog>
    );
}
