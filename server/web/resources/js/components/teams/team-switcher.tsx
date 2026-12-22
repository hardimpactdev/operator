import { router, usePage } from "@inertiajs/react";
import { Check, ChevronsUpDown, Plus, Settings } from "lucide-react";
import { useState } from "react";
import { edit as teamSettings } from "@/actions/App/Http/Controllers/Settings/TeamController";
import { switchMethod } from "@/actions/App/Http/Controllers/Teams/TeamController";
import AppLogoIcon from "@/components/app-logo-icon";
import { CreateTeamDialog } from "@/components/teams/create-team-dialog";
import {
    DropdownMenu,
    DropdownMenuContent,
    DropdownMenuGroup,
    DropdownMenuItem,
    DropdownMenuLabel,
    DropdownMenuSeparator,
    DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import {
    SidebarMenu,
    SidebarMenuButton,
    SidebarMenuItem,
    useSidebar,
} from "@/components/ui/sidebar";
import { useIsMobile } from "@/hooks/use-mobile";
import { initials, type CurrentTeam, type UserTeam } from "@/lib/teams";
import { cn } from "@/lib/utils";

/** The sidebar's top block: the Operator tile and the current team; the menu switches teams. */
export function TeamSwitcher() {
    const { currentTeam, teams } = usePage<{ currentTeam: CurrentTeam | null; teams: UserTeam[] }>()
        .props;
    const { state } = useSidebar();
    const isMobile = useIsMobile();
    const [creating, setCreating] = useState(false);

    const subline = currentTeam
        ? currentTeam.isPersonal
            ? "Personal team"
            : `Team · ${currentTeam.members} ${currentTeam.members === 1 ? "member" : "members"}`
        : "";

    return (
        <SidebarMenu>
            <SidebarMenuItem>
                <DropdownMenu>
                    <DropdownMenuTrigger
                        render={
                            <SidebarMenuButton
                                size="lg"
                                className="rounded-[var(--radius-xl)] p-2 hover:bg-foreground/4 data-[state=open]:bg-foreground/4"
                                data-test="team-switcher"
                            />
                        }
                    >
                        <div className="flex size-8 shrink-0 items-center justify-center rounded-[var(--radius-lg)] bg-sidebar-primary text-sidebar-primary-foreground">
                            <AppLogoIcon aria-hidden="true" className="h-4 w-auto" />
                        </div>
                        <div className="grid min-w-0 flex-1 text-left leading-tight">
                            <span className="truncate text-sm font-semibold">
                                {currentTeam?.name ?? "Operator"}
                            </span>
                            <span className="truncate text-xs text-muted-foreground">
                                {subline}
                            </span>
                        </div>
                        <ChevronsUpDown className="ml-auto size-4" />
                    </DropdownMenuTrigger>
                    <DropdownMenuContent
                        className="min-w-60 rounded-lg"
                        align="start"
                        side={isMobile ? "bottom" : state === "collapsed" ? "right" : "bottom"}
                    >
                        <DropdownMenuGroup>
                            <DropdownMenuLabel className="text-xs text-muted-foreground">
                                Teams
                            </DropdownMenuLabel>
                            {teams.map((team) => (
                                <DropdownMenuItem
                                    key={team.id}
                                    className={cn("gap-2", team.isCurrent && "font-medium")}
                                    data-test="team-switcher-item"
                                    onClick={() => {
                                        if (!team.isCurrent)
                                            router.put(
                                                switchMethod.url(team.slug),
                                                {},
                                                { preserveScroll: true },
                                            );
                                    }}
                                >
                                    <span className="flex size-6 items-center justify-center rounded-md bg-muted text-[11px] font-medium text-muted-foreground">
                                        {initials(team.name)}
                                    </span>
                                    <span className="min-w-0 flex-1 truncate">{team.name}</span>
                                    {team.isPersonal && !team.isCurrent && (
                                        <span className="text-xs text-muted-foreground">
                                            Personal
                                        </span>
                                    )}
                                    {team.isCurrent && <Check className="ml-auto size-4" />}
                                </DropdownMenuItem>
                            ))}
                        </DropdownMenuGroup>
                        <DropdownMenuSeparator />
                        <DropdownMenuItem
                            className="gap-2 text-muted-foreground"
                            onClick={() => setCreating(true)}
                        >
                            <Plus className="size-4" /> New team
                        </DropdownMenuItem>
                        <DropdownMenuItem
                            className="gap-2 text-muted-foreground"
                            onClick={() => router.visit(teamSettings.url())}
                        >
                            <Settings className="size-4" /> Team settings
                        </DropdownMenuItem>
                    </DropdownMenuContent>
                </DropdownMenu>
                <CreateTeamDialog open={creating} onOpenChange={setCreating} />
            </SidebarMenuItem>
        </SidebarMenu>
    );
}
