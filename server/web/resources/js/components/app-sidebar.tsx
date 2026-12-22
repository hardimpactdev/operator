import { usePage } from "@inertiajs/react";
import { Cpu, FileText, LayoutGrid, MonitorSmartphone } from "lucide-react";
import DashboardController from "@/actions/App/Http/Controllers/DashboardController";
import ServerController from "@/actions/App/Http/Controllers/ServerController";
import TranscriptsController from "@/actions/App/Http/Controllers/TranscriptsController";
import DevicesController from "@/actions/App/Http/Controllers/DevicesController";
import { NavMain } from "@/components/nav-main";
import { NavUser } from "@/components/nav-user";
import { TeamSwitcher } from "@/components/teams/team-switcher";
import { Sidebar, SidebarContent, SidebarFooter, SidebarHeader } from "@/components/ui/sidebar";
import type { NavItem } from "@/lib/types";

/** Team navigation, plus Server for operators. */
function navItems(operator: boolean): NavItem[] {
    const items: NavItem[] = [
        { title: "Overview", href: DashboardController.show.url(), icon: LayoutGrid },
        { title: "Transcripts", href: TranscriptsController.index.url(), icon: FileText },
        { title: "Devices", href: DevicesController.index.url(), icon: MonitorSmartphone },
    ];
    if (operator) {
        items.push({ title: "Server", href: ServerController.show.url(), icon: Cpu });
    }

    return items;
}

export function AppSidebar() {
    const { auth } = usePage<{ auth: { user: { is_operator?: boolean } | null } }>().props;

    return (
        <Sidebar collapsible="offcanvas" variant="inset">
            <SidebarHeader className="p-3 pr-12 lg:pr-3">
                <TeamSwitcher />
            </SidebarHeader>

            <SidebarContent className="px-3">
                <NavMain items={navItems(auth.user?.is_operator === true)} />
            </SidebarContent>

            <SidebarFooter className="mt-auto p-3">
                <NavUser />
            </SidebarFooter>
        </Sidebar>
    );
}
