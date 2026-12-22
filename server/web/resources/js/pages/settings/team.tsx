import { Form, Head, router } from "@inertiajs/react";
import { ChevronDown, Ellipsis, Mail, UserPlus, X } from "lucide-react";
import { useState } from "react";
import { destroy, leave, update } from "@/actions/App/Http/Controllers/Settings/TeamController";
import TeamInvitationController from "@/actions/App/Http/Controllers/Teams/TeamInvitationController";
import TeamMemberController from "@/actions/App/Http/Controllers/Teams/TeamMemberController";
import { DeviceRow } from "@/components/devices/device-row";
import { CopyButton } from "@/components/operator/copy-button";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import { InviteMemberDialog } from "@/components/teams/invite-member-dialog";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogTitle,
} from "@/components/ui/dialog";
import {
    DropdownMenu,
    DropdownMenuContent,
    DropdownMenuItem,
    DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import type { Device } from "@/lib/devices";
import { ago } from "@/lib/operator";
import {
    initials,
    type RoleOption,
    type TeamInvitation,
    type TeamMember,
    type TeamPermissions,
} from "@/lib/teams";

type Props = {
    team: { id: number; name: string; isPersonal: boolean };
    members: TeamMember[];
    invitations: TeamInvitation[];
    permissions: TeamPermissions;
    memberDevices: Record<string, Device[]>;
    canLeave: boolean;
    availableRoles: RoleOption[];
};

type Confirm = { title: string; text: string; action: string; run: () => void };

/** Settings → Team: the current team's name, members, invitations; leave or delete it. */
export default function TeamSettings({
    team,
    members,
    invitations,
    permissions,
    memberDevices,
    canLeave,
    availableRoles,
}: Props) {
    const [devicesOf, setDevicesOf] = useState<TeamMember | null>(null);
    const [inviting, setInviting] = useState(false);
    const [deleting, setDeleting] = useState(false);
    const [confirm, setConfirm] = useState<Confirm | null>(null);
    const options = { preserveScroll: true, onFinish: () => setConfirm(null) };
    const now = Math.floor(Date.now() / 1000);

    return (
        <>
            <Head title="Team settings" />

            <section className="grid gap-4">
                <Heading
                    variant="small"
                    title={team.name}
                    description="Manage your team's name, members, and invitations."
                />
                {permissions.canUpdateTeam ? (
                    <Form
                        {...update.form()}
                        options={{ preserveScroll: true }}
                        className="grid gap-4"
                    >
                        {({ processing, errors }) => (
                            <>
                                <div className="grid gap-2">
                                    <Label htmlFor="team-name">Team name</Label>
                                    <Input
                                        id="team-name"
                                        name="name"
                                        defaultValue={team.name}
                                        required
                                    />
                                    <InputError message={errors.name} />
                                </div>
                                <Button type="submit" disabled={processing} className="w-fit">
                                    Save
                                </Button>
                            </>
                        )}
                    </Form>
                ) : null}
            </section>

            <section className="grid gap-4">
                <div className="flex items-end justify-between gap-4">
                    <Heading
                        variant="small"
                        title="Members"
                        description="Owners and admins invite and manage members. Members dictate and manage their own devices."
                    />
                    {permissions.canCreateInvitation && (
                        <Button
                            variant="outline"
                            onClick={() => setInviting(true)}
                            data-test="invite-member"
                        >
                            <UserPlus /> Invite member
                        </Button>
                    )}
                </div>
                <div className="overflow-hidden rounded-xl border border-border">
                    {members.map((member) => {
                        const isOwner = member.role === "owner";

                        return (
                            <div
                                key={member.id}
                                className="flex h-[54px] items-center gap-3 border-b border-border px-4 last:border-b-0"
                            >
                                <span className="flex size-8 shrink-0 items-center justify-center rounded-full bg-muted text-xs font-medium">
                                    {initials(member.name)}
                                </span>
                                <span className="grid min-w-0 flex-1 leading-tight">
                                    <span className="truncate text-sm font-medium">
                                        {member.name}
                                        {member.isYou && (
                                            <span className="font-normal text-muted-foreground">
                                                {" "}
                                                (you)
                                            </span>
                                        )}
                                    </span>
                                    <span className="truncate text-[12.5px] text-muted-foreground">
                                        {member.email}
                                    </span>
                                </span>
                                {permissions.canUpdateMember && !isOwner && !member.isYou ? (
                                    <DropdownMenu>
                                        <DropdownMenuTrigger
                                            render={
                                                <Button
                                                    variant="outline"
                                                    size="sm"
                                                    data-test="member-role"
                                                />
                                            }
                                        >
                                            {member.roleLabel}{" "}
                                            <ChevronDown className="text-muted-foreground" />
                                        </DropdownMenuTrigger>
                                        <DropdownMenuContent align="end">
                                            {availableRoles.map((role) => (
                                                <DropdownMenuItem
                                                    key={role.value}
                                                    onClick={() =>
                                                        role.value !== member.role &&
                                                        router.patch(
                                                            TeamMemberController.update.url(
                                                                member.id,
                                                            ),
                                                            { role: role.value },
                                                            { preserveScroll: true },
                                                        )
                                                    }
                                                >
                                                    {role.label}
                                                </DropdownMenuItem>
                                            ))}
                                        </DropdownMenuContent>
                                    </DropdownMenu>
                                ) : (
                                    <span className="rounded-md bg-muted px-2 py-0.5 text-xs font-medium">
                                        {member.roleLabel}
                                    </span>
                                )}
                                {permissions.canRemoveMember && !isOwner && !member.isYou ? (
                                    <DropdownMenu>
                                        <DropdownMenuTrigger
                                            render={
                                                <Button
                                                    variant="ghost"
                                                    size="icon-sm"
                                                    aria-label={`Actions for ${member.name}`}
                                                />
                                            }
                                        >
                                            <Ellipsis />
                                        </DropdownMenuTrigger>
                                        <DropdownMenuContent align="end">
                                            <DropdownMenuItem onClick={() => setDevicesOf(member)}>
                                                Devices ({memberDevices[member.id]?.length ?? 0})
                                            </DropdownMenuItem>
                                            <DropdownMenuItem
                                                variant="destructive"
                                                onClick={() =>
                                                    setConfirm({
                                                        title: `Remove ${member.name}?`,
                                                        text: `${member.name} loses access to ${team.name} at once. Their account stays.`,
                                                        action: "Remove",
                                                        run: () =>
                                                            router.delete(
                                                                TeamMemberController.destroy.url(
                                                                    member.id,
                                                                ),
                                                                options,
                                                            ),
                                                    })
                                                }
                                            >
                                                Remove from team
                                            </DropdownMenuItem>
                                        </DropdownMenuContent>
                                    </DropdownMenu>
                                ) : (
                                    <span className="w-7" />
                                )}
                            </div>
                        );
                    })}
                </div>
            </section>

            {invitations.length > 0 && (
                <section className="grid gap-4">
                    <Heading
                        variant="small"
                        title="Pending invitations"
                        description="An invitation is valid for 7 days."
                    />
                    {invitations.map((invitation) => (
                        <div
                            key={invitation.code}
                            className="grid grid-cols-[auto_1fr] items-center gap-3 rounded-xl border border-border p-4 sm:grid-cols-[auto_1fr_auto]"
                        >
                            <Mail className="size-[18px] text-muted-foreground" />
                            <div className="min-w-0 leading-tight">
                                <p className="truncate text-sm font-medium">{invitation.email}</p>
                                <p className="text-[12.5px] text-muted-foreground">
                                    {invitation.roleLabel} ·{" "}
                                    {invitation.expired
                                        ? "expired"
                                        : `sent ${invitation.sentAt ? ago(Date.parse(invitation.sentAt) / 1000, now) : ""} by ${invitation.invitedBy}`}
                                </p>
                            </div>
                            <div className="col-span-2 flex flex-wrap gap-1 sm:col-span-1">
                                <CopyButton value={invitation.url} label="Copy link" />
                                {permissions.canCreateInvitation && (
                                    <Button
                                        variant="outline"
                                        size="sm"
                                        onClick={() =>
                                            router.post(
                                                TeamInvitationController.resend.url(
                                                    invitation.code,
                                                ),
                                                {},
                                                { preserveScroll: true },
                                            )
                                        }
                                    >
                                        Resend
                                    </Button>
                                )}
                                {permissions.canCancelInvitation && (
                                    <Button
                                        variant="ghost"
                                        size="sm"
                                        className="text-muted-foreground"
                                        onClick={() =>
                                            router.delete(
                                                TeamInvitationController.destroy.url(
                                                    invitation.code,
                                                ),
                                                {
                                                    preserveScroll: true,
                                                },
                                            )
                                        }
                                    >
                                        <X /> Cancel
                                    </Button>
                                )}
                            </div>
                        </div>
                    ))}
                </section>
            )}

            {canLeave && (
                <section className="grid gap-4">
                    <Heading
                        variant="small"
                        title="Leave team"
                        description={`You lose access to ${team.name}.`}
                    />
                    <Button
                        variant="outline"
                        className="w-fit"
                        onClick={() =>
                            setConfirm({
                                title: `Leave ${team.name}?`,
                                text: "An admin has to invite you again to come back.",
                                action: "Leave team",
                                run: () => router.post(leave.url(), {}, options),
                            })
                        }
                    >
                        Leave {team.name}
                    </Button>
                </section>
            )}

            {permissions.canDeleteTeam && !team.isPersonal && (
                <section className="grid gap-4 pb-6">
                    <Heading
                        variant="small"
                        title="Delete team"
                        description="Removes the team and its invitations. Members keep their accounts."
                    />
                    <Button
                        variant="destructive"
                        className="w-fit"
                        onClick={() => setDeleting(true)}
                    >
                        Delete {team.name}
                    </Button>
                </section>
            )}

            <InviteMemberDialog
                team={team.name}
                roles={availableRoles}
                open={inviting}
                onOpenChange={setInviting}
            />

            <Dialog open={deleting} onOpenChange={setDeleting}>
                <DialogContent className="sm:max-w-md">
                    <DialogTitle>Delete {team.name}?</DialogTitle>
                    <DialogDescription>
                        Type the team's name to confirm. This cannot be undone.
                    </DialogDescription>
                    <Form {...destroy.form()} className="space-y-5">
                        {({ processing, errors }) => (
                            <>
                                <div className="grid gap-2">
                                    <Label htmlFor="delete-name">Team name</Label>
                                    <Input
                                        id="delete-name"
                                        name="name"
                                        placeholder={team.name}
                                        autoFocus
                                        required
                                    />
                                    <InputError message={errors.name} />
                                </div>
                                <DialogFooter className="gap-2">
                                    <DialogClose render={<Button variant="outline" />}>
                                        Cancel
                                    </DialogClose>
                                    <Button
                                        type="submit"
                                        variant="destructive"
                                        disabled={processing}
                                    >
                                        Delete team
                                    </Button>
                                </DialogFooter>
                            </>
                        )}
                    </Form>
                </DialogContent>
            </Dialog>

            <Dialog open={devicesOf !== null} onOpenChange={(open) => !open && setDevicesOf(null)}>
                <DialogContent className="sm:max-w-lg">
                    <DialogTitle>{devicesOf?.name}'s devices</DialogTitle>
                    <DialogDescription>
                        Signed in to {team.name}. Signing one out stops it at once; they can sign in
                        again.
                    </DialogDescription>
                    <div className="overflow-hidden rounded-xl border border-border">
                        {(devicesOf ? (memberDevices[devicesOf.id] ?? []) : []).length === 0 ? (
                            <p className="px-4 py-4 text-sm text-muted-foreground">
                                No devices signed in.
                            </p>
                        ) : (
                            (memberDevices[devicesOf?.id ?? 0] ?? []).map((device) => (
                                <DeviceRow
                                    key={device.id}
                                    device={device}
                                    now={now}
                                    action={
                                        <Button
                                            variant="outline"
                                            size="sm"
                                            onClick={() =>
                                                devicesOf &&
                                                router.delete(
                                                    TeamMemberController.signOutDevice.url({
                                                        member: devicesOf.id,
                                                        device: device.id,
                                                    }),
                                                    { preserveScroll: true },
                                                )
                                            }
                                        >
                                            Sign out
                                        </Button>
                                    }
                                />
                            ))
                        )}
                    </div>
                </DialogContent>
            </Dialog>

            <Dialog open={confirm !== null} onOpenChange={(open) => !open && setConfirm(null)}>
                <DialogContent className="sm:max-w-md">
                    <DialogTitle>{confirm?.title}</DialogTitle>
                    <DialogDescription>{confirm?.text}</DialogDescription>
                    <DialogFooter className="gap-2">
                        <DialogClose render={<Button variant="outline" />}>Cancel</DialogClose>
                        <Button
                            variant="destructive"
                            onClick={() => confirm?.run()}
                            data-test="confirm-team-action"
                        >
                            {confirm?.action}
                        </Button>
                    </DialogFooter>
                </DialogContent>
            </Dialog>
        </>
    );
}
