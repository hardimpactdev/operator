import { useState } from "react";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import type { SettingsAuthenticator } from "@/components/authenticator-item";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import { useClipboard } from "@/hooks/use-clipboard";
import { confirm, store } from "@/routes/keyring/authenticators";

type Props = {
    /** The user's set, without its codes: Keyring only keeps hashes of them. */
    current?: SettingsAuthenticator;
    /** Codes that came with a new sign-in method. They can't be shown again. */
    issued: string[] | null;
    onDismissed: () => void;
    onReplaced: (message: string) => void;
};

export default function RecoveryCodes({ current, issued, onDismissed, onReplaced }: Props) {
    const action = useConfirmedAction();
    const [, copy] = useClipboard();
    const [replacement, setReplacement] = useState<string[] | null>(null);
    const codes = replacement ?? issued;

    const generate = async () => {
        const answer = await action.run(store("recovery"));

        if (answer) {
            setReplacement(answer.data.enrollment.codes);
        }
    };

    const finish = async () => {
        if (replacement === null) {
            onDismissed();

            return;
        }

        // The old codes work until the user says they've saved the new ones.
        const answer = await action.run(confirm("recovery"));

        if (answer) {
            setReplacement(null);
            onDismissed();
            onReplaced(answer.data.message);
        }
    };

    const cancel = () => {
        action.reset();
        setReplacement(null);
    };

    return (
        <div className="space-y-4">
            {codes ? (
                <div className="space-y-4 rounded-xl border border-border bg-muted/50 p-4">
                    <p className="text-sm">
                        Save these recovery codes somewhere safe. Each one signs you in once if you
                        lose your other sign-in methods. You won't see them again.
                    </p>
                    <pre
                        className="overflow-x-auto rounded-md border bg-background px-4 py-3 font-mono text-sm leading-7"
                        data-test="recovery-codes"
                    >
                        {codes.join("\n")}
                    </pre>
                    <div className="flex flex-wrap gap-2">
                        <Button onClick={finish} disabled={action.processing}>
                            I've saved these codes
                        </Button>
                        <Button variant="outline" onClick={() => copy(codes.join("\n"))}>
                            Copy
                        </Button>
                        {replacement && (
                            <Button variant="ghost" onClick={cancel}>
                                Keep my old codes
                            </Button>
                        )}
                    </div>
                </div>
            ) : (
                <>
                    <p className="text-sm text-muted-foreground">
                        {current
                            ? `You have ${current.remaining} recovery codes left.`
                            : "You have no recovery codes."}
                        {current?.replace && " You've used one, so generate a new set."}
                    </p>
                    <Button variant="outline" onClick={generate} disabled={action.processing}>
                        Generate new recovery codes
                    </Button>
                </>
            )}
            <InputError message={action.errors.authenticator ?? action.error ?? undefined} />
        </div>
    );
}
