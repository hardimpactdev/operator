import { usePage } from "@inertiajs/react";
import { useEffect } from "react";
import { toast } from "sonner";

/** Shows what Keyring did before it sent the user to this page. */
export function useStatusToast(): void {
    const { statusMessage } = usePage<{ statusMessage?: string | null }>().props;

    useEffect(() => {
        if (statusMessage) {
            toast(statusMessage);
        }
    }, [statusMessage]);
}
