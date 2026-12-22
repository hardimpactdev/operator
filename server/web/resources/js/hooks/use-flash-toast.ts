import { usePage } from "@inertiajs/react";
import { useEffect } from "react";
import { toast } from "sonner";
import type { FlashToast } from "@/lib/types";

/** Shows the `flash.toast` the server sends after an action (e.g. ClientsController). */
export function useFlashToast(): void {
    const { flash } = usePage<{ flash?: { toast?: FlashToast | null } }>().props;
    const message = flash?.toast;

    useEffect(() => {
        if (message) toast[message.type](message.message);
    }, [message]);
}
