import type { Authenticator } from "@keyringjs/keyring";
import { router } from "@inertiajs/react";
import { Pencil, Trash2 } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { toast } from "sonner";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { destroy, update } from "@/routes/keyring/authenticators";

export type SettingsAuthenticator = Authenticator & {
    addedAgo: string | null;
    lastUsedAgo: string | null;
};

type Props = {
    authenticator: SettingsAuthenticator & { id: string };
    icon: ReactNode;
    /** Whether removing it leaves the account with its password alone. */
    asksPasswordToRemove: boolean;
};

export default function AuthenticatorItem({ authenticator, icon, asksPasswordToRemove }: Props) {
    const action = useConfirmedAction();
    const [mode, setMode] = useState<"view" | "rename" | "remove">("view");
    const [name, setName] = useState(authenticator.name);
    const [password, setPassword] = useState("");
    const passwordId = `remove-password-${authenticator.id}`;
    const nameId = `rename-${authenticator.id}`;

    const show = (next: typeof mode) => {
        action.reset();
        setName(authenticator.name);
        setPassword("");
        setMode(next);
    };

    const finish = (message: string) => {
        toast.success(message);
        show("view");
        router.reload();
    };

    const rename = async (event: FormEvent) => {
        event.preventDefault();
        const answer = await action.run(update(authenticator.id), { name });

        if (answer) {
            finish(answer.data.message);
        }
    };

    const remove = async (event: FormEvent) => {
        event.preventDefault();
        const answer = await action.run(
            destroy(authenticator.id),
            asksPasswordToRemove ? { password } : undefined,
        );

        setPassword("");

        if (answer) {
            finish(answer.data.message);
        }
    };

    return (
        <div className="space-y-4 border-b p-4 last:border-b-0" data-test="authenticator">
            <div className="flex items-center justify-between gap-4">
                <div className="flex items-center gap-4">
                    <div className="flex size-10 shrink-0 items-center justify-center rounded-xl bg-muted text-muted-foreground">
                        {icon}
                    </div>
                    <div className="space-y-1">
                        <p className="font-medium tracking-tight">{authenticator.name}</p>
                        <p className="text-sm text-muted-foreground">
                            Added {authenticator.addedAgo}
                            {authenticator.lastUsedAgo &&
                                ` / Last used ${authenticator.lastUsedAgo}`}
                        </p>
                    </div>
                </div>

                {mode === "view" && (
                    <div className="flex">
                        <Button
                            variant="ghost"
                            size="sm"
                            onClick={() => show("rename")}
                            aria-label={`Rename ${authenticator.name}`}
                        >
                            <Pencil className="size-4" />
                        </Button>
                        <Button
                            variant="ghost"
                            size="sm"
                            className="text-destructive hover:bg-destructive/10 hover:text-destructive"
                            onClick={() => show("remove")}
                            aria-label={`Remove ${authenticator.name}`}
                        >
                            <Trash2 className="size-4" />
                        </Button>
                    </div>
                )}
            </div>

            {mode === "rename" && (
                <form onSubmit={rename} className="grid gap-2">
                    <Label htmlFor={nameId}>Name</Label>
                    <Input
                        id={nameId}
                        value={name}
                        onChange={(event) => setName(event.target.value)}
                        maxLength={64}
                        autoFocus
                        required
                    />
                    <InputError message={action.errors.name} />
                    <div className="flex gap-2">
                        <Button type="submit" size="sm" disabled={action.processing}>
                            Save
                        </Button>
                        <Button
                            type="button"
                            size="sm"
                            variant="ghost"
                            onClick={() => show("view")}
                        >
                            Cancel
                        </Button>
                    </div>
                </form>
            )}

            {mode === "remove" && (
                <form onSubmit={remove} className="grid gap-2">
                    <p className="text-sm">
                        You won't be able to sign in with "{authenticator.name}" any more.
                    </p>
                    {asksPasswordToRemove && (
                        <>
                            <Label htmlFor={passwordId}>Password</Label>
                            <PasswordInput
                                id={passwordId}
                                value={password}
                                onChange={(event) => setPassword(event.target.value)}
                                autoComplete="current-password"
                                autoFocus
                                required
                            />
                            <p className="text-xs text-muted-foreground">
                                This is your last second factor, so your password has to protect
                                your account by itself.
                            </p>
                        </>
                    )}
                    <InputError message={action.errors.password} />
                    <div className="flex gap-2">
                        <Button
                            type="submit"
                            size="sm"
                            variant="destructive"
                            disabled={action.processing}
                        >
                            Remove
                        </Button>
                        <Button
                            type="button"
                            size="sm"
                            variant="ghost"
                            onClick={() => show("view")}
                        >
                            Cancel
                        </Button>
                    </div>
                </form>
            )}

            <InputError message={action.errors.authenticator ?? action.error ?? undefined} />
        </div>
    );
}
