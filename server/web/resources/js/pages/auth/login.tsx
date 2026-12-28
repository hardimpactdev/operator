import type { LoginProps } from "@keyringjs/keyring";
import { Head, useForm, usePage } from "@inertiajs/react";
import type { FormEvent } from "react";
import InputError from "@/components/input-error";
import PasskeyLogin from "@/components/passkey-login";
import PasswordInput from "@/components/password-input";
import TextLink from "@/components/text-link";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Spinner } from "@/components/ui/spinner";
import { toastFirstFormError } from "@/lib/form-errors";
import { register } from "@/routes";
import { store } from "@/routes/login";
import { request } from "@/routes/password";

export default function Login({ status, canResetPassword, canRegister }: LoginProps) {
    const { flash } = usePage<{ flash?: { joiningTeam?: string | null } }>().props;
    const form = useForm({ email: "", password: "", remember: false });
    // A new account from an invitation is verified already. The answer is the same when the
    // address had an account, so it doesn't give that away.
    const message = flash?.joiningTeam
        ? `Log in to start in ${flash.joiningTeam}. If you already had an account, we emailed you what to do next.`
        : status;

    const handleSubmit = (event: FormEvent) => {
        event.preventDefault();
        form.submit(store(), {
            onError: toastFirstFormError,
            onFinish: () => form.reset("password"),
        });
    };

    return (
        <>
            <Head title="Log in" />

            {message && (
                <div className="text-center text-sm font-medium text-success" role="status">
                    {message}
                </div>
            )}

            <PasskeyLogin remember={() => form.data.remember} />

            <form onSubmit={handleSubmit} className="flex flex-col gap-6">
                <div className="grid gap-6">
                    <div className="grid gap-2">
                        <Label htmlFor="email">Email address</Label>
                        <Input
                            id="email"
                            type="email"
                            name="email"
                            value={form.data.email}
                            onChange={(event) => form.setData("email", event.target.value)}
                            required
                            autoFocus
                            tabIndex={1}
                            autoComplete="username webauthn"
                            placeholder="email@example.com"
                        />
                        <InputError message={form.errors.email} />
                    </div>

                    <div className="grid gap-2">
                        <div className="flex items-center">
                            <Label htmlFor="password">Password</Label>
                            {canResetPassword && (
                                <TextLink href={request()} className="ml-auto text-sm" tabIndex={5}>
                                    Forgot your password?
                                </TextLink>
                            )}
                        </div>
                        <PasswordInput
                            id="password"
                            name="password"
                            value={form.data.password}
                            onChange={(event) => form.setData("password", event.target.value)}
                            required
                            tabIndex={2}
                            autoComplete="current-password"
                            placeholder="Password"
                        />
                        <InputError message={form.errors.password} />
                    </div>

                    <div className="flex items-center space-x-3">
                        <Checkbox
                            id="remember"
                            name="remember"
                            checked={form.data.remember}
                            onCheckedChange={(checked) =>
                                form.setData("remember", checked === true)
                            }
                            tabIndex={3}
                        />
                        <Label htmlFor="remember">Remember me</Label>
                    </div>

                    <Button
                        type="submit"
                        className="mt-4 w-full"
                        tabIndex={4}
                        disabled={form.processing}
                        data-test="login-button"
                    >
                        {form.processing && <Spinner />}
                        Log in
                    </Button>
                </div>

                {canRegister && (
                    <p className="text-center text-[13px] text-muted-foreground">
                        No account? <TextLink href={register()}>Create one</TextLink>
                    </p>
                )}
            </form>
        </>
    );
}

Login.layout = {
    title: "Log in to your account",
    description: "Enter your email and password below to log in",
};
