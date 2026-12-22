import { Form } from "@inertiajs/react";
import { useState } from "react";
import { store } from "@/actions/App/Http/Controllers/Teams/TeamInvitationController";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { roleDescriptions, type RoleOption } from "@/lib/teams";
import { cn } from "@/lib/utils";

/** An email address and a role; the invitation link works for 7 days. */
export function InviteMemberDialog({
    team,
    roles,
    open,
    onOpenChange,
}: {
    team: string;
    roles: RoleOption[];
    open: boolean;
    onOpenChange: (open: boolean) => void;
}) {
    const [role, setRole] = useState(roles[0]?.value ?? "member");

    return (
        <Dialog open={open} onOpenChange={onOpenChange}>
            <DialogContent className="sm:max-w-md">
                <DialogTitle>Invite to {team}</DialogTitle>
                <DialogDescription>We email a link. It works for 7 days.</DialogDescription>
                <Form
                    {...store.form()}
                    options={{ preserveScroll: true }}
                    onSuccess={() => onOpenChange(false)}
                    resetOnSuccess
                    className="space-y-5"
                >
                    {({ processing, errors }) => (
                        <>
                            <div className="grid gap-2">
                                <Label htmlFor="invite-email">Email address</Label>
                                <Input
                                    id="invite-email"
                                    name="email"
                                    type="email"
                                    autoFocus
                                    required
                                />
                                <InputError message={errors.email} />
                            </div>
                            <div className="grid gap-2">
                                <Label>Role</Label>
                                <input type="hidden" name="role" value={role} />
                                <div
                                    className="grid grid-cols-2 gap-2"
                                    role="radiogroup"
                                    aria-label="Role"
                                >
                                    {roles.map((option) => (
                                        <button
                                            key={option.value}
                                            type="button"
                                            role="radio"
                                            aria-checked={role === option.value}
                                            onClick={() => setRole(option.value)}
                                            className={cn(
                                                "rounded-lg border border-border p-3 text-left",
                                                role === option.value &&
                                                    "border-foreground bg-muted",
                                            )}
                                        >
                                            <span className="block text-sm font-medium">
                                                {option.label}
                                            </span>
                                            <span className="block text-xs text-muted-foreground">
                                                {roleDescriptions[option.value]}
                                            </span>
                                        </button>
                                    ))}
                                </div>
                                <InputError message={errors.role} />
                            </div>
                            <DialogFooter className="gap-2">
                                <DialogClose render={<Button variant="outline" />}>
                                    Cancel
                                </DialogClose>
                                <Button
                                    type="submit"
                                    disabled={processing}
                                    data-test="send-invitation"
                                >
                                    Send invitation
                                </Button>
                            </DialogFooter>
                        </>
                    )}
                </Form>
            </DialogContent>
        </Dialog>
    );
}
