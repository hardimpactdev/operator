import type { Answer } from "@keyringjs/keyring/headless";
import { useChallenge } from "@keyringjs/keyring/react-headless";
import {
    createContext,
    type ReactNode,
    useCallback,
    useContext,
    useEffect,
    useRef,
    useState,
} from "react";
import { ChallengeFactor, challengeFactors } from "@/components/challenge-factors";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogHeader,
    DialogTitle,
} from "@/components/ui/dialog";
import { Spinner } from "@/components/ui/spinner";
import {
    ConfirmationError,
    type ConfirmationGate,
    type ConfirmedRoute,
    createConfirmationGate,
    sendConfirmed,
} from "@/lib/confirm-action";

type Send = (route: ConfirmedRoute, body?: Record<string, unknown>) => Promise<Answer>;

const ActionConfirmationContext = createContext<Send | null>(null);

function ConfirmationChallenge({ gate }: { gate: ConfirmationGate }) {
    const challenge = useChallenge("confirm", challengeFactors, { navigate: gate.answered });
    const expiresAt = challenge.props?.expiresAt;

    useEffect(() => {
        if (expiresAt) {
            gate.showing(expiresAt);
        }
    }, [gate, expiresAt]);

    return (
        <>
            {challenge.props && <ChallengeFactor challenge={challenge} />}
            {!challenge.props && challenge.loading && <Spinner className="mx-auto" />}
            {challenge.error && <InputError message={challenge.error} />}
        </>
    );
}

/**
 * Asks the user to confirm it's them, in a dialog, when a sensitive action
 * needs it. Send those actions with `useConfirmedAction()`. An Inertia visit
 * would be redirected to the confirm page and lose its body.
 */
export function ActionConfirmationProvider({ children }: { children: ReactNode }) {
    const [open, setOpen] = useState(false);
    const [gate] = useState(() => createConfirmationGate(setOpen));
    const send = useCallback<Send>(
        (route, body) => sendConfirmed(route, body, gate.request),
        [gate],
    );

    // Leaving the page ends whatever still waits for an answer.
    useEffect(() => () => gate.cancel(), [gate]);

    return (
        <ActionConfirmationContext.Provider value={send}>
            {children}

            <Dialog open={open} onOpenChange={(isOpen) => !isOpen && gate.cancel()}>
                <DialogContent>
                    <DialogHeader>
                        <DialogTitle>Confirm it's you</DialogTitle>
                        <DialogDescription>
                            This is a sensitive action, so please confirm it's you to continue.
                        </DialogDescription>
                    </DialogHeader>

                    {open && <ConfirmationChallenge gate={gate} />}

                    <DialogFooter>
                        <Button type="button" variant="outline" onClick={gate.cancel}>
                            Cancel
                        </Button>
                    </DialogFooter>
                </DialogContent>
            </Dialog>
        </ActionConfirmationContext.Provider>
    );
}

const NO_ANSWER = "We couldn't reach the server. Check your connection and reload the page.";

/**
 * The state of one sensitive action. `run()` resolves to the answer when it
 * worked and to null otherwise, with the reason in `errors` or `error`.
 */
export function useConfirmedAction() {
    const send = useContext(ActionConfirmationContext);
    const running = useRef(false);
    const [processing, setProcessing] = useState(false);
    const [errors, setErrors] = useState<Record<string, string>>({});
    const [error, setError] = useState<string | null>(null);

    if (!send) {
        throw new Error("useConfirmedAction must be used within ActionConfirmationProvider.");
    }

    const reset = () => {
        setErrors({});
        setError(null);
    };

    const run: (...request: Parameters<Send>) => Promise<Answer | null> = async (route, body) => {
        if (running.current) {
            return null;
        }

        running.current = true;
        setProcessing(true);
        reset();

        try {
            const answer = await send(route, body);

            if (answer.ok) {
                return answer;
            }

            setErrors(answer.errors);

            if (Object.keys(answer.errors).length === 0) {
                setError(answer.message);
            }
        } catch (caught) {
            setError(caught instanceof ConfirmationError ? caught.message : NO_ANSWER);
        } finally {
            running.current = false;
            setProcessing(false);
        }

        return null;
    };

    return { run, reset, processing, errors, error, setError };
}
