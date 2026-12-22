import { Link, usePage } from "@inertiajs/react";
import type { PropsWithChildren } from "react";
import { buttonVariants } from "@/components/ui/button";
import { useCurrentUrl } from "@/hooks/use-current-url";
import { cn, toUrl } from "@/lib/utils";
import type { NavItem } from "@/lib/types";

const sidebarNavItems: NavItem[] = [
    { title: "Profile", href: "/settings/profile", icon: null },
    { title: "Team", href: "/settings/team", icon: null },
    { title: "Security", href: "/settings/security", icon: null },
    { title: "Appearance", href: "/settings/appearance", icon: null },
];

/** Hauzer's settings: the page title block, a 192 px section nav and a 560 px column. */
export default function SettingsLayout({ children }: PropsWithChildren) {
    const { auth } = usePage<{ auth: { user: { name: string } | null } }>().props;
    const { isCurrentOrParentUrl } = useCurrentUrl();

    return (
        <div className="space-y-6 p-4 sm:px-6 lg:px-8 lg:pt-7">
            <div className="space-y-1">
                <p className="text-[13px] text-muted-foreground">{auth.user?.name}</p>
                <h1 className="text-[27px] leading-tight font-semibold tracking-tight">Settings</h1>
                <p className="text-[13px] text-muted-foreground">
                    Manage your profile and account settings
                </p>
            </div>

            <div className="flex flex-col gap-10 lg:flex-row lg:items-start">
                <aside className="w-full shrink-0 lg:w-48">
                    <nav
                        className="grid grid-cols-2 gap-1 sm:-mx-4 sm:flex sm:overflow-x-auto sm:px-4 sm:pb-1 lg:mx-0 lg:flex-col lg:overflow-visible lg:px-0 lg:pb-0"
                        aria-label="Settings"
                    >
                        {sidebarNavItems.map((item, index) => (
                            <Link
                                key={`${toUrl(item.href)}-${index}`}
                                href={item.href}
                                aria-current={isCurrentOrParentUrl(item.href) ? "page" : undefined}
                                className={cn(
                                    buttonVariants({ variant: "ghost", size: "sm" }),
                                    "h-10 justify-start px-3 text-sm font-medium lg:h-[30px] lg:px-2.5 lg:text-[13.5px]",
                                    { "bg-muted": isCurrentOrParentUrl(item.href) },
                                )}
                            >
                                {item.title}
                            </Link>
                        ))}
                    </nav>
                </aside>

                <div className="w-full max-w-[560px] flex-1">
                    <div className="grid gap-10">{children}</div>
                </div>
            </div>
        </div>
    );
}
