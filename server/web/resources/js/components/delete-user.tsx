import { useState } from "react";
import ProfileController from "@/actions/App/Http/Controllers/Settings/ProfileController";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
    DialogTrigger,
} from "@/components/ui/dialog";

export default function DeleteUser() {
    const action = useConfirmedAction();
    const [open, setOpen] = useState(false);

    const handleDelete = async () => {
        // Make room for the confirmation dialog.
        setOpen(false);

        const answer = await action.run(ProfileController.destroy());

        if (answer) {
            // In full, so nothing of the deleted account stays in memory.
            window.location.assign(answer.data.redirect);
        }
    };

    return (
        <div className="space-y-6">
            <Heading
                variant="small"
                title="Delete account"
                description="Delete your account and all of its resources"
            />
            <div className="space-y-4 rounded-lg border border-red-100 bg-red-50 p-4 dark:border-red-200/10 dark:bg-red-700/10">
                <div className="relative space-y-0.5 text-red-600 dark:text-red-100">
                    <p className="font-medium">Warning</p>
                    <p className="text-sm">Please proceed with caution, this cannot be undone.</p>
                </div>

                <Dialog open={open} onOpenChange={setOpen}>
                    <DialogTrigger
                        render={
                            <Button
                                variant="destructive"
                                disabled={action.processing}
                                data-test="delete-user-button"
                            />
                        }
                    >
                        Delete account
                    </DialogTrigger>
                    <DialogContent>
                        <DialogTitle>Are you sure you want to delete your account?</DialogTitle>
                        <DialogDescription>
                            Once your account is deleted, all of its resources and data will also be
                            permanently deleted. We may ask you to confirm it's you first.
                        </DialogDescription>

                        <DialogFooter className="gap-2">
                            <DialogClose render={<Button variant="secondary" />}>
                                Cancel
                            </DialogClose>
                            <Button
                                variant="destructive"
                                onClick={handleDelete}
                                data-test="confirm-delete-user-button"
                            >
                                Delete account
                            </Button>
                        </DialogFooter>
                    </DialogContent>
                </Dialog>

                <InputError message={action.error ?? undefined} />
            </div>
        </div>
    );
}
