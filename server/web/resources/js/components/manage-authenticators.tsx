import { router } from "@inertiajs/react";
import { Fingerprint, KeyRound, Shield, Smartphone } from "lucide-react";
import { type ReactNode, useState } from "react";
import { toast } from "sonner";
import AddAuthenticatorApp from "@/components/add-authenticator-app";
import AddPasskey from "@/components/add-passkey";
import AuthenticatorItem, { type SettingsAuthenticator } from "@/components/authenticator-item";
import Heading from "@/components/heading";
import RecoveryCodes from "@/components/recovery-codes";

export type Props = {
    authenticators: SettingsAuthenticator[];
    hasPassword: boolean;
    asksPasswordToAdd: boolean;
};

const isStored = (
    authenticator: SettingsAuthenticator,
): authenticator is SettingsAuthenticator & { id: string } => authenticator.id !== null;

function EmptyState({
    icon,
    title,
    description,
}: {
    icon: ReactNode;
    title: string;
    description: string;
}) {
    return (
        <div className="grid grid-cols-[auto_1fr] items-center gap-3 p-4">
            <span className="text-muted-foreground">{icon}</span>
            <div className="min-w-0 space-y-0.5">
                <p className="text-sm font-medium">{title}</p>
                <p className="text-[12.5px] text-muted-foreground">{description}</p>
            </div>
        </div>
    );
}

export default function ManageAuthenticators({
    authenticators,
    hasPassword,
    asksPasswordToAdd,
}: Props) {
    // Only ever in this page's memory, so a reload can't show them again.
    const [issuedCodes, setIssuedCodes] = useState<string[] | null>(null);
    const stored = authenticators.filter(isStored);
    const secondFactors = stored.filter(({ factor }) => factor === "totp" || factor === "passkey");
    const recovery = stored.find(({ factor }) => factor === "recovery");

    const changed = (message: string, recoveryCodes?: string[]) => {
        toast.success(message);

        if (recoveryCodes?.length) {
            setIssuedCodes(recoveryCodes);
        }

        router.reload();
    };

    const list = (factor: string, icon: ReactNode, empty: ReactNode) => {
        const items = secondFactors.filter((authenticator) => authenticator.factor === factor);

        return (
            <div className="overflow-hidden rounded-xl border border-border">
                {items.map((authenticator) => (
                    <AuthenticatorItem
                        key={authenticator.id}
                        authenticator={authenticator}
                        icon={icon}
                        asksPasswordToRemove={hasPassword && secondFactors.length === 1}
                    />
                ))}
                {items.length === 0 && empty}
            </div>
        );
    };

    return (
        <>
            <div className="space-y-6">
                <Heading
                    variant="small"
                    title="Authenticator apps"
                    description="Ask for a code from an authenticator app when you sign in."
                />
                {list(
                    "totp",
                    <Smartphone className="size-5" />,
                    <EmptyState
                        icon={<Shield className="size-[18px]" />}
                        title="No authenticator app."
                        description="Your password alone signs you in, unless you have a passkey."
                    />,
                )}
                <AddAuthenticatorApp asksPassword={asksPasswordToAdd} onAdded={changed} />
            </div>

            <div className="space-y-6">
                <Heading
                    variant="small"
                    title="Passkeys"
                    description="Sign in with Touch ID, Face ID or a security key."
                />
                {list(
                    "passkey",
                    <KeyRound className="size-5" />,
                    <EmptyState
                        icon={<Fingerprint className="size-[18px]" />}
                        title="No passkeys registered."
                        description="A passkey signs you in without a password."
                    />,
                )}
                <AddPasskey asksPassword={asksPasswordToAdd} onAdded={changed} />
            </div>

            {(secondFactors.length > 0 || issuedCodes) && (
                <div className="space-y-6">
                    <Heading
                        variant="small"
                        title="Recovery codes"
                        description="Get back in when you lose your authenticator app or passkey."
                    />
                    <RecoveryCodes
                        current={recovery}
                        issued={issuedCodes}
                        onDismissed={() => setIssuedCodes(null)}
                        onReplaced={changed}
                    />
                </div>
            )}
        </>
    );
}
