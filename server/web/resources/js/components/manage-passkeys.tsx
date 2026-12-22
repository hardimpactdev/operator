import { router } from "@inertiajs/react";
import { Fingerprint } from "lucide-react";
import { destroy } from "@/actions/Laravel/Passkeys/Http/Controllers/PasskeyRegistrationController";
import Heading from "@/components/heading";
import PasskeyItem from "@/components/passkey-item";
import PasskeyRegistration from "@/components/passkey-register";
import type { Passkey } from "@/lib/types";

export type Props = {
    canManagePasskeys?: boolean;
    passkeys?: Passkey[];
};

const EmptyState = () => {
    return (
        <div className="grid grid-cols-[auto_1fr] items-center gap-3 p-4">
            <Fingerprint className="size-[18px] text-muted-foreground" />
            <div className="min-w-0 space-y-0.5">
                <p className="text-sm font-medium">No passkeys registered.</p>
                <p className="text-[12.5px] text-muted-foreground">
                    A passkey signs you in without a password.
                </p>
            </div>
        </div>
    );
};

export default function ManagePasskeys(props: Props) {
    const passkeys = props.passkeys ?? [];

    const handleDelete = (id: number, onError: () => void) => {
        router.delete(destroy.url(id), {
            preserveScroll: true,
            onError,
        });
    };

    const handleRegisterSuccess = () => {
        router.reload();
    };

    if (!(props.canManagePasskeys ?? false)) {
        return null;
    }

    return (
        <section className="grid gap-4">
            <Heading
                variant="small"
                title="Passkeys"
                description="Sign in with Touch ID, Face ID or a security key."
            />

            <div className="overflow-hidden rounded-xl border border-border">
                {passkeys.length > 0 ? (
                    passkeys.map((passkey) => (
                        <PasskeyItem key={passkey.id} passkey={passkey} onDelete={handleDelete} />
                    ))
                ) : (
                    <EmptyState />
                )}
            </div>

            <PasskeyRegistration onSuccess={handleRegisterSuccess} />
        </section>
    );
}
