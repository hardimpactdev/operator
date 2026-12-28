import { Form, Head } from "@inertiajs/react";
import { Button } from "@/components/ui/button";
import { Spinner } from "@/components/ui/spinner";

type Props = {
    email: string;
    url: string;
    expires: string;
    signature: string;
};

export default function EmailVerification({ email, url, expires, signature }: Props) {
    return (
        <>
            <Head title="Verify email" />

            <Form
                action={url}
                method="post"
                transform={(data) => ({ ...data, expires, signature })}
            >
                {({ processing }) => (
                    <div className="space-y-6 text-center text-sm text-muted-foreground">
                        <p>Confirm that {email} is your email address.</p>
                        <Button type="submit" className="w-full" disabled={processing}>
                            {processing && <Spinner />}
                            Verify email address
                        </Button>
                    </div>
                )}
            </Form>
        </>
    );
}

EmailVerification.layout = {
    title: "Verify email",
    description: "One more step to finish setting up your account",
};
