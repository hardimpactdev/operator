/** Teams (app/Http/Controllers/Settings/TeamController.php, HandleInertiaRequests). */
export type CurrentTeam = {
    id: number;
    name: string;
    isPersonal: boolean;
    members: number;
    role: string | null;
};

export type UserTeam = {
    id: number;
    name: string;
    slug: string;
    isPersonal: boolean;
    role: string | null;
    roleLabel: string | null;
    isCurrent: boolean | null;
};

export type TeamMember = {
    id: number;
    name: string;
    email: string;
    role: string;
    roleLabel: string;
    isYou: boolean;
};

export type TeamInvitation = {
    code: string;
    email: string;
    role: string;
    roleLabel: string;
    invitedBy: string;
    sentAt: string | null;
    expired: boolean;
    url: string;
};

export type TeamPermissions = {
    canUpdateTeam: boolean;
    canDeleteTeam: boolean;
    canAddMember: boolean;
    canUpdateMember: boolean;
    canRemoveMember: boolean;
    canCreateInvitation: boolean;
    canCancelInvitation: boolean;
};

export type RoleOption = { value: string; label: string };

export const roleDescriptions: Record<string, string> = {
    member: "Dictates and manages their own devices.",
    admin: "Also invites and manages members.",
};

/** Initials for a team or person: "Acme" → "A", "Sam Rivera" → "SR". */
export function initials(name: string): string {
    const words = name.trim().split(/\s+/).filter(Boolean);
    return (
        words.length > 1 ? words[0][0] + words[words.length - 1][0] : (words[0]?.[0] ?? "?")
    ).toUpperCase();
}
