import { usePoll } from "@inertiajs/react";
import AppLayoutTemplate from "@/components/app-sidebar-layout";
import { ActionConfirmationProvider } from "@/components/action-confirmation-provider";
import type { AppLayoutProps } from "@/lib/types";

// Every page in the app reloads its props every 10 s (scroll, state and form errors stay), so
// usage, devices and server status change without a refresh. Flash props are left out: a new
// token is shown once and must not vanish on the next poll. A hidden tab polls every 100 s.
export const POLL_MS = 10_000;

export default ({ children, breadcrumbs, ...props }: AppLayoutProps) => {
    usePoll(POLL_MS, { except: ["flash"] }, { mode: "rest" });

    return (
        <ActionConfirmationProvider>
            <AppLayoutTemplate breadcrumbs={breadcrumbs} {...props}>
                {children}
            </AppLayoutTemplate>
        </ActionConfirmationProvider>
    );
};
