import { usePage } from "@inertiajs/react";
import { AppContent } from "@/components/app-content";
import { AppShell } from "@/components/app-shell";
import { AppSidebar } from "@/components/app-sidebar";
import { SidebarTrigger } from "@/components/ui/sidebar";
import { Toaster } from "@/components/ui/sonner";
import { useFlashToast } from "@/hooks/use-flash-toast";
import { useStatusToast } from "@/hooks/use-status-toast";
import type { AppLayoutProps } from "@/lib/types";

/** The app shell: the sidebar on the canvas, the page in a floating panel; no header bar. */
export default function AppSidebarLayout({ children }: AppLayoutProps) {
    useFlashToast();
    useStatusToast();

    return (
        <AppShell variant="sidebar">
            <AppSidebar />
            <AppContent variant="sidebar">
                <MobileAppHeader />
                {children}
                <Toaster position="bottom-center" />
            </AppContent>
        </AppShell>
    );
}

function MobileAppHeader() {
    const { auth } = usePage<{ auth: { user: { name: string } | null } }>().props;

    return (
        <header className="sticky top-0 z-30 flex min-h-14 items-center gap-3 border-b border-border bg-background/95 px-3 backdrop-blur lg:hidden">
            <SidebarTrigger
                aria-label="Open navigation menu"
                className="size-10 rounded-[var(--radius-lg)] border border-border bg-background"
            />
            <div className="min-w-0 flex-1">
                <p className="truncate text-sm leading-5 font-semibold">Operator Server</p>
                <p className="truncate text-xs leading-4 text-muted-foreground">
                    {auth.user?.name ?? "Navigation"}
                </p>
            </div>
        </header>
    );
}
