import { type Answer, type Destination, request } from "@keyringjs/keyring/headless";

/** A Wayfinder route, such as `update()` from "@/routes/user-password". */
export type ConfirmedRoute = {
    url: string;
    method: string;
};

type Method = Parameters<typeof request>[0];

export type ConfirmationFailure =
    | "cancelled"
    | "expired"
    | "cannot-confirm"
    | "still-required"
    | "signed-out";

const FAILURE_MESSAGES: Record<ConfirmationFailure, string> = {
    cancelled: "You cancelled the confirmation, so nothing was changed.",
    expired: "The confirmation timed out, so nothing was changed. Please try again.",
    "cannot-confirm":
        "We can't confirm it's you with the sign-in methods on your account, so nothing was changed.",
    "still-required":
        "We still need to confirm it's you, so nothing was changed. Please try again.",
    "signed-out": "You've been signed out, so nothing was changed. Please sign in again.",
};

/** Why a sensitive action was not carried out. The action itself never ran. */
export class ConfirmationError extends Error {
    readonly reason: ConfirmationFailure;

    constructor(reason: ConfirmationFailure, message?: string | null) {
        super(message || FAILURE_MESSAGES[reason]);
        this.name = "ConfirmationError";
        this.reason = reason;
    }
}

function assertNotRefused(answer: Answer): Answer {
    const status = answer.error?.status;

    if (status === 403 && answer.data?.status === "cannot-confirm") {
        throw new ConfirmationError("cannot-confirm", answer.message);
    }

    if (status === 401) {
        throw new ConfirmationError("signed-out");
    }

    return answer;
}

/**
 * Send a sensitive request. When Keyring answers 423, `confirm` asks the user
 * to prove it's them, and the same request is sent once more. It is never sent
 * a third time, and not again at all when `confirm` rejects.
 */
export async function sendConfirmed(
    route: ConfirmedRoute,
    body: unknown,
    confirm: () => Promise<void>,
): Promise<Answer> {
    const send = () => request(route.method.toUpperCase() as Method, route.url, body);
    const first = assertNotRefused(await send());

    if (first.error?.status !== 423) {
        return first;
    }

    await confirm();

    const second = assertNotRefused(await send());

    if (second.error?.status === 423) {
        throw new ConfirmationError("still-required");
    }

    return second;
}

export type ConfirmationGate = ReturnType<typeof createConfirmationGate>;

/**
 * The one confirmation that can be open at a time. Requests that need it while
 * it's open wait for the same answer.
 */
export function createConfirmationGate(onOpenChange: (open: boolean) => void) {
    let pending: {
        promise: Promise<void>;
        resolve: () => void;
        reject: (error: ConfirmationError) => void;
    } | null = null;
    let attempt: string | null = null;

    function close(settle: (current: NonNullable<typeof pending>) => void): void {
        if (pending === null) {
            return;
        }

        const current = pending;
        pending = null;
        attempt = null;
        onOpenChange(false);
        settle(current);
    }

    function fail(reason: ConfirmationFailure, message?: string | null): void {
        close(({ reject }) => reject(new ConfirmationError(reason, message)));
    }

    return {
        request(): Promise<void> {
            if (pending === null) {
                let resolve!: () => void;
                let reject!: (error: ConfirmationError) => void;
                const promise = new Promise<void>((onResolve, onReject) => {
                    resolve = onResolve;
                    reject = onReject;
                });

                pending = { promise, resolve, reject };
                onOpenChange(true);
            }

            return pending.promise;
        },

        /**
         * Tell the gate which attempt the dialog shows, by when it expires.
         * Keyring replaces an attempt that ran out with one that no longer
         * belongs to this request, so confirming that would prove too little.
         */
        showing(expiresAt: string): void {
            attempt ??= expiresAt;

            if (attempt !== expiresAt) {
                fail("expired");
            }
        },

        /** Follow the answer that ends the confirmation. */
        answered(to: Pick<Destination, "status" | "page" | "httpStatus" | "answer">): void {
            if (to.status === "authenticated") {
                close(({ resolve }) => resolve());
            } else if (to.page === "login" || to.httpStatus === 401) {
                fail("signed-out");
            } else {
                fail("cannot-confirm", to.answer.message);
            }
        },

        cancel: (): void => fail("cancelled"),
    };
}
