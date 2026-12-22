import { Form } from "@inertiajs/react";
import { Shield } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import Heading from "@/components/heading";
import TwoFactorSetupModal from "@/components/two-factor-setup-modal";
import { Button } from "@/components/ui/button";
import { useTwoFactorAuth } from "@/hooks/use-two-factor-auth";
import { disable, enable, show } from "@/routes/two-factor";

export type Props = {
    canManageTwoFactor?: boolean;
    twoFactorEnabled?: boolean;
    twoFactorPending?: boolean;
    continueTwoFactorSetup?: boolean;
};

export default function ManageTwoFactor(props: Props) {
    const twoFactorEnabled = props.twoFactorEnabled ?? false;
    const twoFactorPending = props.twoFactorPending ?? false;
    const continueTwoFactorSetup = props.continueTwoFactorSetup ?? false;

    const {
        qrCodeSvg,
        hasSetupData,
        manualSetupKey,
        clearSetupData,
        clearTwoFactorAuthData,
        fetchSetupData,
        recoveryCodesList,
        errors,
    } = useTwoFactorAuth();
    const [showSetupModal, setShowSetupModal] = useState<boolean>(false);
    const prevTwoFactorEnabled = useRef(twoFactorEnabled);

    useEffect(() => {
        if (prevTwoFactorEnabled.current && !twoFactorEnabled) {
            clearTwoFactorAuthData();
        }

        prevTwoFactorEnabled.current = twoFactorEnabled;
    }, [twoFactorEnabled, clearTwoFactorAuthData]);

    useEffect(() => {
        if (continueTwoFactorSetup && twoFactorPending) {
            setShowSetupModal(true);
        }
    }, [continueTwoFactorSetup, twoFactorPending]);

    if (!(props.canManageTwoFactor ?? false)) {
        return null;
    }

    const action = twoFactorEnabled ? (
        <Form action={disable()}>
            {({ processing }) => (
                <Button
                    variant="outline"
                    type="submit"
                    disabled={processing}
                    className="w-full sm:w-auto"
                >
                    Disable two-factor
                </Button>
            )}
        </Form>
    ) : hasSetupData ? (
        <Button
            variant="outline"
            onClick={() => setShowSetupModal(true)}
            className="w-full sm:w-auto"
        >
            Continue setup
        </Button>
    ) : twoFactorPending ? (
        <Form action={show()}>
            {({ processing }) => (
                <Button
                    variant="outline"
                    type="submit"
                    disabled={processing}
                    className="w-full sm:w-auto"
                >
                    Continue setup
                </Button>
            )}
        </Form>
    ) : (
        <Form action={enable()} onSuccess={() => setShowSetupModal(true)}>
            {({ processing }) => (
                <Button
                    variant="outline"
                    type="submit"
                    disabled={processing}
                    className="w-full sm:w-auto"
                >
                    Enable two-factor
                </Button>
            )}
        </Form>
    );

    // Hauzer's row card: icon, what it is and its state, the action.
    return (
        <section className="grid gap-4">
            <Heading
                variant="small"
                title="Two-factor authentication"
                description="Ask for a code from an authenticator app when you sign in."
            />
            <div className="grid gap-3 rounded-xl border border-border p-4 sm:grid-cols-[auto_1fr_auto] sm:items-center">
                <Shield className="size-[18px] text-muted-foreground" />
                <div className="min-w-0 space-y-0.5">
                    <p className="text-sm font-medium">Authenticator app</p>
                    <p className="text-[12.5px] text-muted-foreground">
                        {twoFactorEnabled
                            ? "Enabled"
                            : twoFactorPending || hasSetupData
                              ? "Setup not finished"
                              : "Not enabled"}
                    </p>
                </div>
                {action}
            </div>

            <TwoFactorSetupModal
                isOpen={showSetupModal}
                onClose={() => setShowSetupModal(false)}
                twoFactorEnabled={twoFactorEnabled}
                qrCodeSvg={qrCodeSvg}
                manualSetupKey={manualSetupKey}
                recoveryCodesList={recoveryCodesList}
                clearSetupData={clearSetupData}
                fetchSetupData={fetchSetupData}
                errors={errors}
            />
        </section>
    );
}
