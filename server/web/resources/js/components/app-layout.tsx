import { usePage, usePoll } from "@inertiajs/react";
import AppLayoutTemplate from "@/components/app-sidebar-layout";
import { ActionConfirmationProvider } from "@/components/action-confirmation-provider";
import type { AppLayoutProps } from "@/lib/types";

// Every page in the app reloads its props every 10 s (scroll, state and form errors stay), so
// usage, devices and server status change without a refresh. Flash props are left out: a new
// token is shown once and must not vanish on the next poll. A hidden tab polls every 100 s.
export const POLL_MS = 10_000;

// Confirming it's you and adding a sign-in method keep their progress in the session between two
// requests. A poll that overlaps one saves the session as it was before and loses that progress.
const WITHOUT_POLL = ["settings/profile", "settings/security"];

function Poll() {
    usePoll(POLL_MS, { except: ["flash"] }, { mode: "rest" });

    return null;
}

export default ({ children, breadcrumbs, ...props }: AppLayoutProps) => {
    const { component } = usePage();

    return (
        <ActionConfirmationProvider>
            {!WITHOUT_POLL.includes(component) && <Poll />}
            <AppLayoutTemplate breadcrumbs={breadcrumbs} {...props}>
                {children}
            </AppLayoutTemplate>
        </ActionConfirmationProvider>
    );
};
