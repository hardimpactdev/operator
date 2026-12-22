import { router } from "@inertiajs/react";
import { useState } from "react";
import ServerController from "@/actions/App/Http/Controllers/ServerController";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
} from "@/components/ui/dialog";
import { autoWeights, type WeightMode, type Weights } from "@/lib/operator";
import { cn } from "@/lib/utils";

const labels: Record<"bf16" | "int8", string> = { bf16: "16-bit", int8: "8-bit Dictionary model" };

const options: { value: WeightMode; label: string; description: string }[] = [
    {
        value: "auto",
        label: "Auto",
        description: "16-bit on cards with 20 GB or more, the 8-bit Dictionary model below that.",
    },
    {
        value: "bf16",
        label: "16-bit",
        description: "Best quality. Needs about 18.5 GB of GPU memory.",
    },
    {
        value: "int8",
        label: "8-bit Dictionary model",
        description:
            "Fits 16 GB cards (about 14.7 GB). Speech stays 16-bit; Dictionary decisions take about 25 ms longer.",
    },
];

/** Model precision (operators): Auto, 16-bit or the 8-bit Dictionary model; a change that alters what loads restarts the engine. */
export function PrecisionPanel({ weights }: { weights: Weights }) {
    const [chosen, setChosen] = useState<WeightMode>(weights.mode);
    const [confirming, setConfirming] = useState(false);
    const loads = chosen === "auto" ? autoWeights(weights.card_gb) : chosen;
    const restarts = loads !== weights.active;

    function save() {
        router.put(
            ServerController.updatePrecision.url(),
            { weights: chosen },
            {
                preserveScroll: true,
                onFinish: () => setConfirming(false),
            },
        );
    }

    return (
        <div className="grid gap-4 p-4">
            <p className="text-[13px] text-muted-foreground">
                Running:{" "}
                <span className="font-medium text-foreground">{labels[weights.active]}</span> (
                {weights.reason}).
                {weights.fixed && " OPERATOR_SERVER_WEIGHTS sets it on this server."}
            </p>
            <div
                className="grid gap-3 sm:grid-cols-3"
                role="radiogroup"
                aria-label="Model precision"
            >
                {options.map((option) => (
                    <button
                        key={option.value}
                        type="button"
                        role="radio"
                        aria-checked={chosen === option.value}
                        disabled={weights.fixed}
                        data-test={`precision-${option.value}`}
                        onClick={() => setChosen(option.value)}
                        className={cn(
                            "grid gap-1 rounded-lg border border-border p-3 text-left disabled:opacity-60",
                            chosen === option.value && "border-foreground bg-muted",
                        )}
                    >
                        <span className="text-sm font-medium">{option.label}</span>
                        <span className="text-xs text-muted-foreground">{option.description}</span>
                    </button>
                ))}
            </div>
            {!weights.fixed && chosen !== weights.mode && (
                <div className="flex items-center gap-3">
                    <Button
                        data-test="save-precision"
                        onClick={() => (restarts ? setConfirming(true) : save())}
                    >
                        Save
                    </Button>
                    <span className="text-[13px] text-muted-foreground">
                        {restarts
                            ? `Loads the models in ${labels[loads]}: the server restarts.`
                            : `Keeps running in ${labels[loads]}.`}
                    </span>
                </div>
            )}

            <Dialog open={confirming} onOpenChange={setConfirming}>
                <DialogContent className="sm:max-w-md">
                    <DialogTitle>Restart the server in {labels[loads]}?</DialogTitle>
                    <DialogDescription>
                        The models load again, which takes about a minute. Devices use their local
                        models meanwhile.
                    </DialogDescription>
                    <DialogFooter className="gap-2">
                        <DialogClose render={<Button variant="outline" />}>Cancel</DialogClose>
                        <Button data-test="confirm-precision" onClick={save}>
                            Restart
                        </Button>
                    </DialogFooter>
                </DialogContent>
            </Dialog>
        </div>
    );
}
