import type { ReactNode } from "react";

import { cn } from "@/lib/utils";

type PageHeaderProps = {
    eyebrow?: ReactNode;
    title: ReactNode;
    description?: ReactNode;
    actions?: ReactNode;
    className?: string;
};

export function PageHeader({ eyebrow, title, description, actions, className }: PageHeaderProps) {
    return (
        <header
            data-test="page-header"
            className={cn(
                "flex shrink-0 flex-col gap-4 px-4 pt-5 sm:flex-row sm:items-start sm:justify-between sm:px-6 lg:px-8 lg:pt-7",
                className,
            )}
        >
            <div className="min-w-0">
                {eyebrow ? <p className="text-[13px] text-muted-foreground">{eyebrow}</p> : null}
                <h1
                    data-test="page-title"
                    className="text-[27px] leading-[1.15] font-semibold tracking-[-0.02em]"
                >
                    {title}
                </h1>
                {description ? (
                    <p className="mt-1.5 text-[13px] text-muted-foreground">{description}</p>
                ) : null}
            </div>

            {actions ? <div className="flex shrink-0 flex-wrap gap-2">{actions}</div> : null}
        </header>
    );
}
