import { cn } from "@/lib/utils";

/**
 * Hauzer's list tables: transparent 12 px header, 46 px rows, hairlines edge to edge. "page" tables
 * run full-bleed with their first and last column aligned to the page title; "card" tables sit
 * inside a card.
 */
export type TableInset = "card" | "page";

const edges: Record<TableInset, string> = {
    card: "first:pl-4 last:pr-4",
    page: "first:pl-4 last:pr-4 sm:first:pl-6 sm:last:pr-6 lg:first:pl-8 lg:last:pr-8",
};

export const tableHead = "border-b border-border text-left text-xs text-muted-foreground";
export const tableRow = "border-b border-border last:border-b-0 hover:bg-muted/60";

export function headCell(inset: TableInset, className?: string) {
    return cn("h-10 px-3 font-medium whitespace-nowrap", edges[inset], className);
}

export function bodyCell(inset: TableInset, className?: string) {
    return cn("h-[46px] px-3 whitespace-nowrap", edges[inset], className);
}
