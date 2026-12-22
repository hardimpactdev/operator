import { Head } from "@inertiajs/react";
import { Monitor, Moon, Sun } from "lucide-react";
import Heading from "@/components/heading";
import { Button } from "@/components/ui/button";
import { type Appearance as AppearanceMode, useAppearance } from "@/hooks/use-appearance";
import { cn } from "@/lib/utils";
import AppearanceController from "@/actions/App/Http/Controllers/Settings/AppearanceController";

const options: { value: AppearanceMode; label: string; description: string; icon: typeof Sun }[] = [
    { value: "light", label: "Light", description: "Use the light interface.", icon: Sun },
    { value: "dark", label: "Dark", description: "Use the dark interface.", icon: Moon },
    { value: "system", label: "System", description: "Follow your device setting.", icon: Monitor },
];

/** Hauzer's appearance cards: icon, name and a line each; the chosen one is outlined. */
export default function Appearance() {
    const { appearance, updateAppearance } = useAppearance();

    return (
        <>
            <Head title="Appearance settings" />

            <section className="grid gap-4">
                <Heading
                    variant="small"
                    title="Appearance"
                    description="Choose how Operator Server looks on this device."
                />
                <div className="grid gap-3 sm:grid-cols-3">
                    {options.map(({ value, label, description, icon: Icon }) => {
                        const active = appearance === value;

                        return (
                            <Button
                                key={value}
                                type="button"
                                variant="outline"
                                className={cn(
                                    "h-auto flex-col items-start justify-start gap-3 rounded-lg p-4 text-left whitespace-normal sm:h-auto",
                                    active &&
                                        "border-foreground bg-muted text-foreground dark:border-foreground dark:bg-muted",
                                )}
                                aria-pressed={active}
                                data-test={`appearance-${value}`}
                                onClick={() => updateAppearance(value)}
                            >
                                <Icon className="size-5 text-muted-foreground" />
                                <span className="grid gap-1">
                                    <span className="text-sm font-medium">{label}</span>
                                    <span className="text-xs font-normal text-muted-foreground">
                                        {description}
                                    </span>
                                </span>
                            </Button>
                        );
                    })}
                </div>
            </section>
        </>
    );
}

Appearance.layout = {
    breadcrumbs: [
        {
            title: "Appearance settings",
            href: AppearanceController.edit(),
        },
    ],
};
