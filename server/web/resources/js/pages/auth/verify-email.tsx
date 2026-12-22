import { Form, Head } from "@inertiajs/react";
import { Button } from "@/components/ui/button";
import { Spinner } from "@/components/ui/spinner";
import { send } from "@/routes/verification";

type Props = {
    status?: string;
};

export default function VerifyEmail({ status }: Props) {
    return (
        <>
            <Head title="Verify email" />

            <div className="space-y-6 text-center text-sm text-muted-foreground">
                <p>Please verify your email address by clicking the link we sent you.</p>

                {status === "verification-link-sent" && (
                    <p className="font-medium text-green-600">
                        A new verification link has been sent to your email address.
                    </p>
                )}

                <Form action={send()}>
                    {({ processing }) => (
                        <Button type="submit" className="w-full" disabled={processing}>
                            {processing && <Spinner />}
                            Resend verification email
                        </Button>
                    )}
                </Form>
            </div>
        </>
    );
}

VerifyEmail.layout = {
    title: "Verify email",
    description: "Confirm your email address to continue",
};
