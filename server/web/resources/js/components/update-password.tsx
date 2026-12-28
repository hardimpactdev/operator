import { router } from "@inertiajs/react";
import { type FormEvent, useState } from "react";
import { toast } from "sonner";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import PasswordInput from "@/components/password-input";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { update } from "@/routes/user-password";

type Props = {
    hasPassword: boolean;
    asksCurrentPassword: boolean;
    minimumLength: number;
};

const EMPTY = { current_password: "", password: "", password_confirmation: "" };

export default function UpdatePassword({ hasPassword, asksCurrentPassword, minimumLength }: Props) {
    const action = useConfirmedAction();
    const [data, setData] = useState(EMPTY);

    const fields: Array<{ name: keyof typeof EMPTY; label: string; autoComplete: string }> = [
        ...(asksCurrentPassword
            ? [
                  {
                      name: "current_password" as const,
                      label: "Current password",
                      autoComplete: "current-password",
                  },
              ]
            : []),
        { name: "password", label: "New password", autoComplete: "new-password" },
        { name: "password_confirmation", label: "Confirm password", autoComplete: "new-password" },
    ];

    const handleSubmit = async (event: FormEvent) => {
        event.preventDefault();
        const { current_password, ...changed } = data;
        const answer = await action.run(
            update(),
            asksCurrentPassword ? { current_password, ...changed } : changed,
        );

        setData(EMPTY);

        if (answer) {
            toast.success(answer.data.message);
            router.reload();
        }
    };

    return (
        <div className="space-y-6">
            <Heading
                variant="small"
                title={hasPassword ? "Update password" : "Set a password"}
                description={`Use a long password of at least ${minimumLength} characters. Changing it signs you out in every other browser.`}
            />

            <form onSubmit={handleSubmit} className="space-y-6">
                {fields.map(({ name, label, autoComplete }) => (
                    <div key={name} className="grid gap-2">
                        <Label htmlFor={name}>{label}</Label>
                        <PasswordInput
                            id={name}
                            name={name}
                            value={data[name]}
                            onChange={(event) =>
                                setData((current) => ({ ...current, [name]: event.target.value }))
                            }
                            autoComplete={autoComplete}
                            passwordrules={
                                name === "current_password"
                                    ? undefined
                                    : `minlength: ${minimumLength};`
                            }
                            required
                        />
                        <InputError message={action.errors[name]} />
                    </div>
                ))}

                <InputError message={action.error ?? undefined} />

                <Button
                    type="submit"
                    disabled={action.processing}
                    data-test="update-password-button"
                >
                    Save
                </Button>
            </form>
        </div>
    );
}
