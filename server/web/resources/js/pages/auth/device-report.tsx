import { Form, Head } from "@inertiajs/react";
import { Button } from "@/components/ui/button";
import { Spinner } from "@/components/ui/spinner";

type Props = {
    device: string;
    url: string;
    expires: string;
    signature: string;
};

export default function DeviceReport({ device, url, expires, signature }: Props) {
    return (
        <>
            <Head title="Report a browser" />

            <Form
                action={url}
                method="post"
                transform={(data) => ({ ...data, expires, signature })}
            >
                {({ processing }) => (
                    <div className="space-y-6 text-center text-sm text-muted-foreground">
                        <p>If you don't recognise {device}, sign it out of your account.</p>
                        <Button type="submit" className="w-full" disabled={processing}>
                            {processing && <Spinner />}
                            Sign that browser out
                        </Button>
                    </div>
                )}
            </Form>
        </>
    );
}

DeviceReport.layout = {
    title: "This wasn't me",
    description: "Sign out a browser you don't recognise",
};
