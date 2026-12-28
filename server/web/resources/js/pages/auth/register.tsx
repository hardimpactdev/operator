import { Form, Head } from "@inertiajs/react";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import TextLink from "@/components/text-link";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Spinner } from "@/components/ui/spinner";
import { toastFirstFormError } from "@/lib/form-errors";
import { login } from "@/routes";
import { store } from "@/routes/register";

/** Sign-up: the new account starts with its own team. */
export default function Register() {
    return (
        <>
            <Head title="Create account" />
            <Form
                {...store.form()}
                resetOnSuccess={["password", "password_confirmation"]}
                onError={toastFirstFormError}
                className="flex flex-col gap-5"
            >
                {({ processing, errors }) => (
                    <>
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
                                type="email"
                                autoComplete="email"
                                required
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
                            data-test="register"
                        >
                            {processing && <Spinner />} Create account
                        </Button>
                        <p className="text-center text-[13px] text-muted-foreground">
                            Already have an account? <TextLink href={login()}>Log in</TextLink>
                        </p>
                    </>
                )}
            </Form>
        </>
    );
}

Register.layout = {
    title: "Create your Operator account",
    description:
        "You start with your own team. Invite others later. We email you a link to verify your address first.",
};
