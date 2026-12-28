import { createCredential, supportsWebAuthn } from "@keyringjs/keyring";
import { errorMessage, isAbort } from "@keyringjs/keyring/headless";
import { type FormEvent, useState } from "react";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { confirm, store } from "@/routes/keyring/authenticators";

type Props = {
    asksPassword: boolean;
    onAdded: (message: string, recoveryCodes?: string[]) => void;
};

const BROWSERS: Array<[RegExp, string]> = [
    [/Edg/, "Edge"],
    [/OPR|OPiOS/, "Opera"],
    [/Firefox|FxiOS/, "Firefox"],
    [/Chrome|CriOS/, "Chrome"],
    [/Safari/, "Safari"],
];
const SYSTEMS: Array<[RegExp, string]> = [
    [/iPhone/, "iPhone"],
    [/iPad|Macintosh(?=.*Mobile)/, "iPad"],
    [/Android/, "Android"],
    [/Mac/, "Mac"],
    [/Windows/, "Windows"],
];

function suggestedName(userAgent: string): string {
    const match = (names: typeof BROWSERS) =>
        names.find(([pattern]) => pattern.test(userAgent))?.[1];

    return [match(BROWSERS), match(SYSTEMS)].filter(Boolean).join(" on ") || "Passkey";
}

export default function AddPasskey({ asksPassword, onAdded }: Props) {
    const action = useConfirmedAction();
    const [open, setOpen] = useState(false);
    const [prompting, setPrompting] = useState(false);
    const [name, setName] = useState("");
    const [password, setPassword] = useState("");
    const busy = action.processing || prompting;

    const start = () => {
        setName(suggestedName(navigator.userAgent));
        setOpen(true);

        if (!supportsWebAuthn()) {
            action.setError("This browser doesn't support passkeys.");
        }
    };

    const close = () => {
        action.reset();
        setOpen(false);
        setPassword("");
    };

    const add = async (event: FormEvent) => {
        event.preventDefault();
        const started = await action.run(store("passkey"), asksPassword ? { password } : {});

        if (!started) {
            return;
        }

        setPassword("");
        setPrompting(true);

        let credential: Record<string, unknown>;

        try {
            credential = await createCredential(started.data.enrollment.options);
        } catch (error) {
            action.setError(isAbort(error) ? "The passkey wasn't added." : errorMessage(error));

            return;
        } finally {
            setPrompting(false);
        }

        const added = await action.run(confirm("passkey"), { name, credential });

        if (added) {
            close();
            onAdded(added.data.message, added.data.recoveryCodes);
        }
    };

    if (!open) {
        return (
            <Button variant="outline" onClick={start}>
                Add passkey
            </Button>
        );
    }

    return (
        <form onSubmit={add} className="space-y-4 rounded-xl border border-border bg-muted/50 p-4">
            <div className="grid gap-2">
                <Label htmlFor="passkey-name">Passkey name</Label>
                <Input
                    id="passkey-name"
                    value={name}
                    onChange={(event) => setName(event.target.value)}
                    maxLength={64}
                    required
                />
                <p className="text-xs text-muted-foreground">
                    A name helps you recognise this passkey later.
                </p>
                <InputError message={action.errors.name} />
            </div>

            {asksPassword && (
                <div className="grid gap-2">
                    <Label htmlFor="passkey-password">Password</Label>
                    <PasswordInput
                        id="passkey-password"
                        value={password}
                        onChange={(event) => setPassword(event.target.value)}
                        autoComplete="current-password"
                        required
                    />
                    <InputError message={action.errors.password} />
                </div>
            )}

            <InputError
                message={
                    action.errors.credential ??
                    action.errors.authenticator ??
                    action.error ??
                    undefined
                }
            />

            <div className="flex gap-2">
                <Button type="submit" disabled={busy}>
                    {busy ? "Adding..." : "Add passkey"}
                </Button>
                <Button type="button" variant="ghost" onClick={close}>
                    Cancel
                </Button>
            </div>
        </form>
    );
}
