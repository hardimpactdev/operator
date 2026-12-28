import { REGEXP_ONLY_DIGITS } from "input-otp";
import { type FormEvent, useState } from "react";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";
import { Label } from "@/components/ui/label";
import { confirm, store } from "@/routes/keyring/authenticators";

type Props = {
    asksPassword: boolean;
    onAdded: (message: string, recoveryCodes?: string[]) => void;
};

const CODE_LENGTH = 6;

export default function AddAuthenticatorApp({ asksPassword, onAdded }: Props) {
    const action = useConfirmedAction();
    const [open, setOpen] = useState(false);
    const [name, setName] = useState("Authenticator app");
    const [password, setPassword] = useState("");
    const [code, setCode] = useState("");
    const [setup, setSetup] = useState<{ secret: string; qr: string } | null>(null);
    const failure =
        action.errors.authenticator ?? action.error ?? (setup ? action.errors.password : undefined);

    const close = () => {
        action.reset();
        setOpen(false);
        setSetup(null);
        setPassword("");
        setCode("");
    };

    const begin = async (event: FormEvent) => {
        event.preventDefault();
        const answer = await action.run(store("totp"), {
            name,
            ...(asksPassword && { password }),
        });

        setPassword("");

        if (answer) {
            setSetup(answer.data.enrollment);
        }
    };

    const finish = async (event: FormEvent) => {
        event.preventDefault();
        const answer = await action.run(confirm("totp"), { code });

        setCode("");

        if (answer) {
            close();
            onAdded(answer.data.message, answer.data.recoveryCodes);
        }
    };

    if (!open) {
        return (
            <Button variant="outline" onClick={() => setOpen(true)}>
                Add authenticator app
            </Button>
        );
    }

    return (
        <form
            onSubmit={setup ? finish : begin}
            className="space-y-4 rounded-xl border border-border bg-muted/50 p-4"
        >
            {setup ? (
                <>
                    <p className="text-sm">
                        Scan the QR code with your authenticator app, or enter the key by hand. Then
                        type the code it shows.
                    </p>
                    <img
                        src={`data:image/svg+xml;utf8,${encodeURIComponent(setup.qr)}`}
                        alt="QR code for your authenticator app"
                        className="size-48 rounded-lg bg-white p-2"
                    />
                    <div className="grid gap-2">
                        <Label htmlFor="totp-secret">Key</Label>
                        <Input
                            id="totp-secret"
                            value={setup.secret}
                            readOnly
                            className="font-mono"
                        />
                    </div>
                    <div className="grid gap-2">
                        <Label htmlFor="totp-code">Code</Label>
                        <InputOTP
                            id="totp-code"
                            maxLength={CODE_LENGTH}
                            value={code}
                            onChange={setCode}
                            disabled={action.processing}
                            pattern={REGEXP_ONLY_DIGITS}
                            autoComplete="one-time-code"
                            autoFocus
                        >
                            <InputOTPGroup>
                                {Array.from({ length: CODE_LENGTH }, (_, index) => (
                                    <InputOTPSlot key={index} index={index} />
                                ))}
                            </InputOTPGroup>
                        </InputOTP>
                        <InputError message={action.errors.code} />
                    </div>
                </>
            ) : (
                <>
                    <div className="grid gap-2">
                        <Label htmlFor="totp-name">Name</Label>
                        <Input
                            id="totp-name"
                            value={name}
                            onChange={(event) => setName(event.target.value)}
                            maxLength={64}
                            required
                        />
                        <InputError message={action.errors.name} />
                    </div>
                    {asksPassword && (
                        <div className="grid gap-2">
                            <Label htmlFor="totp-password">Password</Label>
                            <PasswordInput
                                id="totp-password"
                                value={password}
                                onChange={(event) => setPassword(event.target.value)}
                                autoComplete="current-password"
                                required
                            />
                            <InputError message={action.errors.password} />
                        </div>
                    )}
                </>
            )}

            <InputError message={failure} />

            <div className="flex gap-2">
                <Button
                    type="submit"
                    disabled={action.processing || (setup !== null && code.length < CODE_LENGTH)}
                >
                    {setup ? "Turn on" : "Continue"}
                </Button>
                <Button type="button" variant="ghost" onClick={close}>
                    Cancel
                </Button>
            </div>
        </form>
    );
}
