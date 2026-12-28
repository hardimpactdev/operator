import { router } from "@inertiajs/react";
import { type FormEvent, useState } from "react";
import { toast } from "sonner";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { destroy, store } from "@/routes/keyring/email";

export type PendingEmail = {
    email: string;
    confirmed: boolean;
    needsCurrentConfirmation: boolean;
};

type Props = {
    email: string;
    pending: PendingEmail | null;
};

function whatIsLeft({ email, confirmed, needsCurrentConfirmation }: PendingEmail): string {
    if (confirmed) {
        return "Open the link we sent to your current address to finish.";
    }

    return needsCurrentConfirmation
        ? `Open the links we sent to ${email} and to your current address to finish.`
        : `Open the link we sent to ${email} to finish.`;
}

export default function UpdateEmail({ email, pending }: Props) {
    const action = useConfirmedAction();
    const [newEmail, setNewEmail] = useState("");

    const finish = (message: string) => {
        toast.success(message);
        setNewEmail("");
        router.reload();
    };

    const request = async (event: FormEvent) => {
        event.preventDefault();
        const answer = await action.run(store(), { email: newEmail });

        if (answer) {
            finish(answer.data.message);
        }
    };

    const cancel = async () => {
        const answer = await action.run(destroy());

        if (answer) {
            finish(answer.data.message);
        }
    };

    return (
        <div className="space-y-6">
            <Heading
                variant="small"
                title="Email address"
                description={`You sign in with ${email}`}
            />

            {pending ? (
                <div className="space-y-4 rounded-xl border border-border bg-muted/50 p-4">
                    <p className="text-sm" data-test="pending-email">
                        Your address changes to <strong>{pending.email}</strong> once it's
                        confirmed. {whatIsLeft(pending)}
                    </p>
                    <Button variant="outline" onClick={cancel} disabled={action.processing}>
                        Cancel the change
                    </Button>
                </div>
            ) : (
                <form onSubmit={request} className="space-y-6">
                    <div className="grid gap-2">
                        <Label htmlFor="new-email">New email address</Label>
                        <Input
                            id="new-email"
                            type="email"
                            value={newEmail}
                            onChange={(event) => setNewEmail(event.target.value)}
                            autoComplete="email"
                            placeholder="email@example.com"
                            required
                        />
                        <InputError message={action.errors.email} />
                    </div>
                    <Button
                        type="submit"
                        disabled={action.processing}
                        data-test="update-email-button"
                    >
                        Change email address
                    </Button>
                </form>
            )}

            <InputError message={action.error ?? undefined} />
        </div>
    );
}
