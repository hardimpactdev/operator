import type { AuthenticatorSummary, ChallengeProps } from "@keyringjs/keyring";
import { REGEXP_ONLY_DIGITS } from "input-otp";
import { type FormEvent, type ReactNode, useEffect } from "react";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";
import { Label } from "@/components/ui/label";
import { Spinner } from "@/components/ui/spinner";

/**
 * What the login challenge, the confirm page and the confirm dialog have in
 * common. Keyring's Inertia and headless hooks both return this.
 */
export type FactorChallenge = {
    props: ChallengeProps;
    form: {
        data: Record<string, any>;
        setData: (key: string, value: any) => void;
        errors: Record<string, any>;
        processing: boolean;
    };
    submit: (data?: Record<string, unknown>) => unknown;
    verifyKey: () => unknown;
    switchTo: (option: AuthenticatorSummary) => unknown;
};

type FactorProps = { challenge: FactorChallenge };

const TOTP_LENGTH = 6;

function FactorForm({ challenge, children }: FactorProps & { children: ReactNode }) {
    const handleSubmit = (event: FormEvent) => {
        event.preventDefault();
        challenge.submit();
    };

    return (
        <form onSubmit={handleSubmit} className="grid gap-4">
            {children}
            <Button type="submit" className="w-full" disabled={challenge.form.processing}>
                {challenge.form.processing && <Spinner />}
                Continue
            </Button>
        </form>
    );
}

function PasswordFactor({ challenge }: FactorProps) {
    const { data, setData, errors } = challenge.form;

    return (
        <FactorForm challenge={challenge}>
            <div className="grid gap-2">
                <Label htmlFor="challenge-password">Password</Label>
                <PasswordInput
                    id="challenge-password"
                    value={data.password}
                    onChange={(event) => setData("password", event.target.value)}
                    autoComplete="current-password"
                    autoFocus
                    required
                />
                <InputError message={errors.password} />
            </div>
        </FactorForm>
    );
}

function TotpFactor({ challenge }: FactorProps) {
    const { data, setData, errors, processing } = challenge.form;

    return (
        <FactorForm challenge={challenge}>
            <div className="grid justify-items-center gap-2 text-center">
                <Label htmlFor="challenge-code">
                    Enter the code from {challenge.props.authenticator.name}
                </Label>
                <InputOTP
                    id="challenge-code"
                    maxLength={TOTP_LENGTH}
                    value={data.code}
                    onChange={(value) => setData("code", value)}
                    disabled={processing}
                    pattern={REGEXP_ONLY_DIGITS}
                    autoComplete="one-time-code"
                    autoFocus
                >
                    <InputOTPGroup>
                        {Array.from({ length: TOTP_LENGTH }, (_, index) => (
                            <InputOTPSlot key={index} index={index} />
                        ))}
                    </InputOTPGroup>
                </InputOTP>
                <InputError message={errors.code} />
            </div>
        </FactorForm>
    );
}

function RecoveryFactor({ challenge }: FactorProps) {
    const { data, setData, errors } = challenge.form;

    return (
        <FactorForm challenge={challenge}>
            <div className="grid gap-2">
                <Label htmlFor="challenge-recovery-code">Recovery code</Label>
                <Input
                    id="challenge-recovery-code"
                    value={data.code}
                    onChange={(event) => setData("code", event.target.value)}
                    autoComplete="off"
                    autoCapitalize="none"
                    spellCheck={false}
                    autoFocus
                    required
                />
                <p className="text-xs text-muted-foreground">Each recovery code works once.</p>
                <InputError message={errors.code} />
            </div>
        </FactorForm>
    );
}

function KeyFactor({ challenge }: FactorProps) {
    const { errors, processing } = challenge.form;
    const { factor, authenticator, challenge: options } = challenge.props;

    // Keyring aborts the prompt when the page goes, so a second mount has to ask again.
    useEffect(() => {
        void challenge.verifyKey();
    }, [factor, authenticator.id, options]);

    return (
        <div className="grid gap-2">
            <Button
                type="button"
                className="w-full"
                onClick={() => challenge.verifyKey()}
                disabled={processing}
            >
                {processing && <Spinner />}
                Use {authenticator.name}
            </Button>
            <InputError message={errors.credential} className="text-center" />
        </div>
    );
}

/** One line for each factor registered in KeyringServiceProvider. */
export const challengeFactors: Record<string, (props: FactorProps) => ReactNode> = {
    password: PasswordFactor,
    totp: TotpFactor,
    recovery: RecoveryFactor,
    passkey: KeyFactor,
};

export function ChallengeFactor({ challenge }: FactorProps) {
    const { factor, authenticator, alternatives, canTrustDevice } = challenge.props;
    const Factor = challengeFactors[factor];

    return (
        <div className="grid gap-4">
            {Factor ? (
                <Factor key={`${factor}:${authenticator.id}`} challenge={challenge} />
            ) : (
                <p className="text-sm text-muted-foreground">
                    {authenticator.name} can't be used here.
                </p>
            )}

            {canTrustDevice && (
                <div className="flex items-center space-x-3">
                    <Checkbox
                        id="challenge-trust"
                        checked={challenge.form.data.trust}
                        onCheckedChange={(checked) =>
                            challenge.form.setData("trust", checked === true)
                        }
                    />
                    <Label htmlFor="challenge-trust">Trust this browser and don't ask again</Label>
                </div>
            )}

            {alternatives.length > 0 && (
                <div className="grid gap-1 text-center text-sm text-muted-foreground">
                    <span>Or use another way</span>
                    {alternatives.map((option) => (
                        <Button
                            key={`${option.factor}:${option.id}`}
                            type="button"
                            variant="link"
                            size="sm"
                            onClick={() => challenge.switchTo(option)}
                        >
                            {option.name}
                        </Button>
                    ))}
                </div>
            )}
        </div>
    );
}
