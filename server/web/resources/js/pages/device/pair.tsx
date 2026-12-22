import { Head } from "@inertiajs/react";
import { useEffect, useState } from "react";
import AuthSimpleLayout from "@/components/auth-simple-layout";
import { Button } from "@/components/ui/button";

export default function PairLanding({ platform }: { platform: string }) {
    const [appUrl, setAppUrl] = useState<string | null>(null);
    useEffect(() => {
        const code = new URLSearchParams(window.location.hash.slice(1)).get("code");
        if (code && /^[a-zA-Z0-9]{48}$/.test(code)) {
            setAppUrl(`operator://pair?${new URLSearchParams({ server: platform, code })}`);
        }
    }, [platform]);
    return (
        <AuthSimpleLayout
            title="Connect your iPhone"
            description="Open Operator to confirm this server and connect your iPhone."
        >
            <Head title="Connect your iPhone">
                <meta name="referrer" content="no-referrer" />
            </Head>
            <p className="break-all text-sm text-muted-foreground">{platform}</p>
            {appUrl ? (
                <Button nativeButton={false} render={<a href={appUrl} />}>
                    Open Operator
                </Button>
            ) : (
                <p className="text-sm">Scan a new QR code from the server’s Devices page.</p>
            )}
            <p className="text-sm text-muted-foreground">
                Operator must be installed on this iPhone.
            </p>
        </AuthSimpleLayout>
    );
}
