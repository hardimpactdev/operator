<?php

declare(strict_types=1);

namespace App\Http\Controllers\Teams;

use App\Enums\TeamRole;
use App\Http\Controllers\Controller;
use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Http\Requests\Teams\UpdateTeamMemberRequest;
use App\Models\Device;
use App\Models\User;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Gate;

/** Members of the current team: change a role, remove a member. The owner stays. */
class TeamMemberController extends Controller
{
    public function update(UpdateTeamMemberRequest $request, User $member): RedirectResponse
    {
        $team = TeamSettings::team(TeamSettings::user($request));
        Gate::authorize('updateMember', $team);
        $membership = $team->memberships()->where('user_id', $member->id)->firstOrFail();
        abort_if($membership->role === TeamRole::Owner, 403, 'The owner keeps their role.');
        $membership->update(['role' => TeamRole::from($request->string('role')->toString())]);

        return back()->with('toast', ['type' => 'success', 'message' => "{$member->name} is now ".$membership->role->label().'.']);
    }

    public function destroy(Request $request, User $member): RedirectResponse
    {
        $team = TeamSettings::team(TeamSettings::user($request));
        Gate::authorize('removeMember', $team);
        $membership = $team->memberships()->where('user_id', $member->id)->firstOrFail();
        abort_if($membership->role === TeamRole::Owner, 403, 'The owner cannot be removed.');
        $membership->delete();
        $team->devices()->where('user_id', $member->id)->get()->each(fn (Device $d) => $d->signOut());
        $member->moveOutOf($team);

        return back()->with('toast', ['type' => 'success', 'message' => "{$member->name} is removed from {$team->name}."]);
    }

    /** Owners and admins sign out a member's device in this team (support). */
    public function signOutDevice(Request $request, User $member, Device $device): RedirectResponse
    {
        $team = TeamSettings::team(TeamSettings::user($request));
        Gate::authorize('removeMember', $team);
        abort_unless($device->team_id === $team->id && $device->user_id === $member->id, 404);
        $device->signOut();

        return back()->with('toast', ['type' => 'success', 'message' => "{$device->name} is signed out."]);
    }
}
