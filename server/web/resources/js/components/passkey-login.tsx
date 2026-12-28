import { usePasskeyLogin } from "@keyringjs/keyring/react";
import { KeyRound } from "lucide-react";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import { Separator } from "@/components/ui/separator";
import { Spinner } from "@/components/ui/spinner";
import { useErrorToast } from "@/hooks/use-error-toast";

type Props = {
    /** Whether "remember me" is ticked, read when the passkey is used. */
    remember: () => boolean;
};

/**
 * Also offers passkeys in the autofill of an email field with
 * autoComplete="username webauthn".
 */
export default function PasskeyLogin({ remember }: Props) {
    const { supported, processing, error, signIn } = usePasskeyLogin({ autofill: true, remember });

    useErrorToast(error);

    if (!supported) {
        return null;
    }

    return (
        <div>
            <div className="grid gap-2">
                <Button
                    type="button"
                    variant="outline"
                    className="w-full"
                    onClick={() => signIn()}
                    disabled={processing}
                >
                    {processing ? <Spinner /> : <KeyRound className="size-4" />}
                    Sign in with a passkey
                </Button>
                {error && <InputError message={error} className="text-center" />}
            </div>

            <div className="relative my-6">
                <div className="absolute inset-0 flex items-center">
                    <Separator className="w-full" />
                </div>
                <div className="relative flex justify-center text-xs uppercase">
                    <span className="bg-background px-2 text-muted-foreground">
                        Or continue with email
                    </span>
                </div>
            </div>
        </div>
    );
}
