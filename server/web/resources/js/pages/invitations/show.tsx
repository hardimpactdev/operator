import { Form, Head, Link, router } from "@inertiajs/react";
import { accept, decline } from "@/actions/App/Http/Controllers/InvitationController";
import AuthSimpleLayout from "@/components/auth-simple-layout";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import TextLink from "@/components/text-link";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { toastFirstFormError } from "@/lib/form-errors";
import { login, logout } from "@/routes";
import { store } from "@/routes/register";

type Props = {
    invitation: {
        code: string;
        email: string;
        team: string;
        invitedBy: string;
        roleLabel: string;
        valid: boolean;
    };
    signedInAs: string | null;
    emailMatches: boolean;
    /** From the invitation's email. Null for the link the team copies. */
    proof: string | null;
};

/** An invitation link: sign up into the team, log in to accept, or accept or decline. */
export default function InvitationShow({ invitation, signedInAs, emailMatches, proof }: Props) {
    if (!invitation.valid) {
        return (
            <AuthSimpleLayout
                title="This invitation is no longer valid"
                description={`Ask ${invitation.invitedBy} to invite you to ${invitation.team} again.`}
            >
                <Head title="Invitation" />
                <TextLink href={login()} className="text-center text-sm">
                    Log in
                </TextLink>
            </AuthSimpleLayout>
        );
    }

    const title = `Join ${invitation.team} on Operator`;
    const description = `${invitation.invitedBy} invited you as ${invitation.roleLabel.toLowerCase()}.`;

    if (signedInAs !== null) {
        return (
            <AuthSimpleLayout title={title} description={description}>
                <Head title="Invitation" />
                {emailMatches ? (
                    <div className="grid gap-3">
                        <Button
                            className="w-full"
                            onClick={() => router.post(accept.url(invitation.code))}
                            data-test="accept-invitation"
                        >
                            Join {invitation.team}
                        </Button>
                        <Button
                            variant="outline"
                            className="w-full"
                            onClick={() => router.delete(decline.url(invitation.code))}
                        >
                            Decline
                        </Button>
                    </div>
                ) : (
                    <div className="grid gap-3 text-center text-sm text-muted-foreground">
                        <p>
                            This invitation is for {invitation.email}. You are logged in as{" "}
                            {signedInAs}.
                        </p>
                        <Button
                            variant="outline"
                            nativeButton={false}
                            render={<Link href={logout()} method="post" as="button" />}
                        >
                            Log out
                        </Button>
                    </div>
                )}
            </AuthSimpleLayout>
        );
    }

    return (
        <AuthSimpleLayout title={title} description={description}>
            <Head title="Invitation" />
            <Form {...store.form()} onError={toastFirstFormError} className="grid gap-5">
                {({ processing, errors }) => (
                    <>
                        <input type="hidden" name="invitation" value={invitation.code} />
                        {proof ? (
                            <input type="hidden" name="invitation_proof" value={proof} />
                        ) : (
                            <p className="text-center text-sm text-muted-foreground">
                                We email you a link to verify your address first. Then log in and
                                open this invitation again to join.
                            </p>
                        )}
                        <div className="grid gap-1.5">
                            <Label htmlFor="name">Name</Label>
                            <Input id="name" name="name" autoComplete="name" autoFocus required />
                            <InputError message={errors.name} />
                        </div>
                        <div className="grid gap-1.5">
                            <Label htmlFor="email">Email address</Label>
                            <Input
                                id="email"
                                name="email"
                                value={invitation.email}
                                readOnly
                                className="bg-muted text-muted-foreground"
                            />
                            <InputError message={errors.email} />
                        </div>
                        <div className="grid gap-1.5">
                            <Label htmlFor="password">Password</Label>
                            <PasswordInput
                                id="password"
                                name="password"
                                autoComplete="new-password"
                                required
                            />
                            <InputError message={errors.password} />
                        </div>
                        <div className="grid gap-1.5">
                            <Label htmlFor="password_confirmation">Confirm password</Label>
                            <PasswordInput
                                id="password_confirmation"
                                name="password_confirmation"
                                autoComplete="new-password"
                                required
                            />
                        </div>
                        <Button
                            type="submit"
                            className="w-full"
                            disabled={processing}
                            data-test="join-team"
                        >
                            {proof ? "Create account and join" : "Create account"}
                        </Button>
                        <p className="text-center text-[13px] text-muted-foreground">
                            Already have an account?{" "}
                            <TextLink href={login()}>Log in to accept</TextLink>
                        </p>
                    </>
                )}
            </Form>
        </AuthSimpleLayout>
    );
}
