import { Form, Head } from "@inertiajs/react";
import { Button } from "@/components/ui/button";
import { Spinner } from "@/components/ui/spinner";

type Props = {
    action: "confirm" | "revert";
    url: string;
    token: string;
};

export default function EmailChange({ action, url, token }: Props) {
    const isConfirming = action === "confirm";

    return (
        <>
            <Head title="Change email address" />

            <Form action={url} method="post" transform={(data) => ({ ...data, token })}>
                {({ processing }) => (
                    <div className="space-y-6 text-center text-sm text-muted-foreground">
                        <p>
                            {isConfirming
                                ? "Confirm that you want to change the email address of your account."
                                : "Keep your old email address. This signs you out everywhere, and you'll be asked to reset your password."}
                        </p>
                        <Button type="submit" className="w-full" disabled={processing}>
                            {processing && <Spinner />}
                            {isConfirming ? "Confirm the change" : "Undo the change"}
                        </Button>
                    </div>
                )}
            </Form>
        </>
    );
}

EmailChange.layout = {
    title: "Change email address",
    description: "You opened a link from one of our emails",
};
