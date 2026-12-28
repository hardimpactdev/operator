import { Form, Head, Link, usePage } from "@inertiajs/react";
import ProfileController from "@/actions/App/Http/Controllers/Settings/ProfileController";
import DeleteUser from "@/components/delete-user";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import UpdateEmail, { type PendingEmail } from "@/components/update-email";
import { toastFirstFormError } from "@/lib/form-errors";
import type { Auth } from "@/lib/types";
import { send } from "@/routes/verification";

type PageProps = {
    auth: Auth & {
        user: NonNullable<Auth["user"]>;
    };
};

type Props = {
    pendingEmail: PendingEmail | null;
    status?: string;
};

export default function Profile({ pendingEmail, status }: Props) {
    const { auth } = usePage<PageProps>().props;

    return (
        <>
            <Head title="Profile settings" />

            <h1 className="sr-only">Profile settings</h1>

            <div className="space-y-6">
                <Heading variant="small" title="Profile" description="Update your name" />

                <Form
                    action={ProfileController.update()}
                    options={{
                        preserveScroll: true,
                    }}
                    onError={toastFirstFormError}
                    className="space-y-6"
                >
                    {({ processing, errors }) => (
                        <>
                            <div className="grid gap-2">
                                <Label htmlFor="name">Name</Label>

                                <Input
                                    id="name"
                                    className="mt-1 block w-full"
                                    defaultValue={auth.user.name}
                                    name="name"
                                    required
                                    autoComplete="name"
                                    placeholder="Full name"
                                />

                                <InputError className="mt-2" message={errors.name} />
                            </div>

                            <Button
                                type="submit"
                                disabled={processing}
                                data-test="update-profile-button"
                            >
                                Save
                            </Button>
                        </>
                    )}
                </Form>
            </div>

            <UpdateEmail email={auth.user.email} pending={pendingEmail} />

            {auth.user.email_verified_at === null && (
                <div>
                    <p className="text-sm text-muted-foreground">
                        Your email address is unverified.{" "}
                        <Link
                            href={send()}
                            as="button"
                            className="text-foreground underline decoration-neutral-300 underline-offset-4 transition-colors duration-300 ease-out hover:decoration-current! dark:decoration-neutral-500"
                        >
                            Click here to re-send the verification email.
                        </Link>
                    </p>

                    {status === "verification-link-sent" && (
                        <div className="mt-2 text-sm font-medium text-green-600">
                            A new verification link has been sent to your email address.
                        </div>
                    )}
                </div>
            )}

            <DeleteUser />
        </>
    );
}

Profile.layout = {
    breadcrumbs: [
        {
            title: "Profile settings",
            href: ProfileController.edit(),
        },
    ],
};
