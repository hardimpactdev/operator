export default function Heading({
    title,
    description,
    variant = "default",
}: {
    title: string;
    description?: string;
    variant?: "default" | "small";
}) {
    if (variant === "small") {
        // A settings section (Hauzer: 17 px title, 13.5 px muted line).
        return (
            <header className="space-y-1">
                <h2 className="text-[17px] font-semibold tracking-tight">{title}</h2>
                {description && (
                    <p className="text-[13.5px] text-muted-foreground">{description}</p>
                )}
            </header>
        );
    }

    return (
        <header className="mb-8 space-y-0.5">
            <h2 className="text-xl font-semibold tracking-tight">{title}</h2>
            {description && <p className="text-sm text-muted-foreground">{description}</p>}
        </header>
    );
}
