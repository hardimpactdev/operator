import { Link } from "@inertiajs/react";
import {
    SidebarMenu,
    SidebarMenuButton,
    SidebarMenuItem,
    useSidebar,
} from "@/components/ui/sidebar";
import { useCurrentUrl } from "@/hooks/use-current-url";
import type { NavItem } from "@/lib/types";

export function NavMain({ items = [] }: { items: NavItem[] }) {
    const { isCurrentUrl } = useCurrentUrl();
    const { isMobile, setOpenMobile } = useSidebar();

    function closeMobileNavigation() {
        if (isMobile) {
            setOpenMobile(false);
        }
    }

    return (
        <SidebarMenu className="mt-3.5 gap-0.5">
            {items.map((item) => (
                <SidebarMenuItem key={item.title}>
                    <SidebarMenuButton
                        render={<Link href={item.href} prefetch onClick={closeMobileNavigation} />}
                        isActive={isCurrentUrl(item.href)}
                        className="h-11 px-3 text-base lg:h-[34px] lg:px-2.5 lg:text-sm"
                    >
                        {item.icon && <item.icon className="text-muted-foreground" />}
                        <span>{item.title}</span>
                    </SidebarMenuButton>
                </SidebarMenuItem>
            ))}
        </SidebarMenu>
    );
}
