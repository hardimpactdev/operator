import { Form } from "@inertiajs/react";
import { store } from "@/actions/App/Http/Controllers/Teams/TeamController";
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

/** A new team; you become its owner and work in it at once. */
export function CreateTeamDialog({
    open,
    onOpenChange,
}: {
    open: boolean;
    onOpenChange: (open: boolean) => void;
}) {
    return (
        <Dialog open={open} onOpenChange={onOpenChange}>
            <DialogContent className="sm:max-w-md">
                <DialogTitle>New team</DialogTitle>
                <DialogDescription>You become its owner and can invite others.</DialogDescription>
                <Form {...store.form()} onSuccess={() => onOpenChange(false)} className="space-y-5">
                    {({ processing, errors }) => (
                        <>
                            <div className="grid gap-2">
                                <Label htmlFor="team-name">Team name</Label>
                                <Input
                                    id="team-name"
                                    name="name"
                                    placeholder="Acme"
                                    autoFocus
                                    required
                                />
                                <InputError message={errors.name} />
                            </div>
                            <DialogFooter className="gap-2">
                                <DialogClose render={<Button variant="outline" />}>
                                    Cancel
                                </DialogClose>
                                <Button type="submit" disabled={processing} data-test="create-team">
                                    Create team
                                </Button>
                            </DialogFooter>
                        </>
                    )}
                </Form>
            </DialogContent>
        </Dialog>
    );
}
