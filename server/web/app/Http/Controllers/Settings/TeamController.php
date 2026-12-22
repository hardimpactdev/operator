<?php

declare(strict_types=1);

namespace App\Http\Controllers\Settings;

use App\Enums\TeamPermission;
use App\Enums\TeamRole;
use App\Http\Controllers\Controller;
use App\Http\Requests\Teams\DeleteTeamRequest;
use App\Http\Requests\Teams\SaveTeamRequest;
use App\Models\Device;
use App\Models\Membership;
use App\Models\Team;
use App\Models\TeamInvitation;
use App\Models\User;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Gate;
use Inertia\Inertia;
use Inertia\Response;

/** Settings → Team: the user's current team (name, members, invitations, leave, delete). */
class TeamController extends Controller
{
    public function edit(Request $request): Response
    {
        $user = self::user($request);
        $team = self::team($user);

        return Inertia::render('settings/team', [
            'team' => ['id' => $team->id, 'name' => $team->name, 'isPersonal' => $team->is_personal],
            'members' => $team->memberships()->with('user')->orderBy('id')->get()->map(fn (Membership $m): array => [
                'id' => $m->user->id,
                'name' => $m->user->name,
                'email' => $m->user->email,
                'role' => $m->role->value,
                'roleLabel' => $m->role->label(),
                'isYou' => $m->user->is($user),
            ])->values(),
            'invitations' => $team->invitations()->with('inviter')->whereNull('accepted_at')->latest()->get()
                ->map(fn (TeamInvitation $i): array => [
                    'code' => $i->code,
                    'email' => $i->email,
                    'role' => $i->role->value,
                    'roleLabel' => $i->role->label(),
                    'invitedBy' => $i->inviter->name,
                    'sentAt' => $i->updated_at?->toIso8601String(),
                    'expired' => $i->isExpired(),
                    'url' => url('/invitations/'.$i->code),
                ])->values(),
            // Owners and admins see members' devices in this team (name, platform, last used) for support.
            'memberDevices' => $user->hasTeamPermission($team, TeamPermission::RemoveMember)
                ? $team->devices()->with('team')->orderByDesc('last_used_at')->get()
                    ->groupBy('user_id')->map(fn ($devices) => $devices->map(fn (Device $d): array => $d->toSummary())->values())
                : (object) [],
            'permissions' => $user->toTeamPermissions($team),
            'canLeave' => Gate::allows('leave', $team),
            'availableRoles' => TeamRole::assignable(),
        ]);
    }

    public function update(SaveTeamRequest $request): RedirectResponse
    {
        $team = self::team(self::user($request));
        Gate::authorize('update', $team);
        $team->update(['name' => $request->string('name')->toString()]);

        return back()->with('toast', ['type' => 'success', 'message' => 'Team saved.']);
    }

    public function leave(Request $request): RedirectResponse
    {
        $user = self::user($request);
        $team = self::team($user);
        Gate::authorize('leave', $team);
        $team->memberships()->where('user_id', $user->id)->delete();
        $team->devices()->where('user_id', $user->id)->get()->each(fn (Device $d) => $d->signOut());
        $user->moveOutOf($team);

        return to_route('dashboard')->with('toast', ['type' => 'success', 'message' => "You left {$team->name}."]);
    }

    public function destroy(DeleteTeamRequest $request): RedirectResponse
    {
        $user = self::user($request);
        $team = $request->team();

        DB::transaction(function () use ($team): void {
            $team->devices()->get()->each(fn (Device $device) => $device->signOut());
            User::where('current_team_id', $team->id)->get()
                ->each(fn (User $member) => $member->moveOutOf($team));
            $team->invitations()->delete();
            $team->memberships()->delete();
            $team->delete();
        });
        $user->refresh();

        return to_route('dashboard')->with('toast', ['type' => 'success', 'message' => "{$team->name} is deleted."]);
    }

    public static function user(Request $request): User
    {
        $user = $request->user();
        abort_unless($user instanceof User, 403);

        return $user;
    }

    public static function team(User $user): Team
    {
        $team = $user->currentTeam;
        abort_unless($team instanceof Team, 404);

        return $team;
    }
}
