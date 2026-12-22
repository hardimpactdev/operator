<?php

declare(strict_types=1);

namespace App\Http\Controllers\Teams;

use App\Enums\TeamRole;
use App\Http\Controllers\Controller;
use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Http\Requests\Teams\CreateTeamInvitationRequest;
use App\Models\TeamInvitation;
use App\Notifications\Teams\TeamInvitation as TeamInvitationMail;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Gate;
use Illuminate\Support\Facades\Notification;

/** Invitations to the current team: send, resend, cancel. A link is valid for 7 days. */
class TeamInvitationController extends Controller
{
    public const int VALID_DAYS = 7;

    public function store(CreateTeamInvitationRequest $request): RedirectResponse
    {
        $team = $request->team();
        Gate::authorize('inviteMember', $team);
        $invitation = $team->invitations()->create([
            'email' => $request->string('email')->toString(),
            'role' => TeamRole::from($request->string('role')->toString()),
            'invited_by' => TeamSettings::user($request)->id,
            'expires_at' => now()->addDays(self::VALID_DAYS),
        ]);
        self::send($invitation);

        return to_route('settings.team.edit')->with('toast', ['type' => 'success', 'message' => "Invitation sent to {$invitation->email}."]);
    }

    public function resend(Request $request, TeamInvitation $invitation): RedirectResponse
    {
        $team = TeamSettings::team(TeamSettings::user($request));
        abort_unless($invitation->team_id === $team->id && $invitation->accepted_at === null, 404);
        Gate::authorize('inviteMember', $team);
        $invitation->update(['expires_at' => now()->addDays(self::VALID_DAYS)]);
        $invitation->touch();
        self::send($invitation);

        return to_route('settings.team.edit')->with('toast', ['type' => 'success', 'message' => "Invitation sent to {$invitation->email} again."]);
    }

    public function destroy(Request $request, TeamInvitation $invitation): RedirectResponse
    {
        $team = TeamSettings::team(TeamSettings::user($request));
        abort_unless($invitation->team_id === $team->id, 404);
        Gate::authorize('cancelInvitation', $team);
        $invitation->delete();

        return to_route('settings.team.edit')->with('toast', ['type' => 'success', 'message' => 'Invitation cancelled.']);
    }

    private static function send(TeamInvitation $invitation): void
    {
        Notification::route('mail', $invitation->email)->notify(new TeamInvitationMail($invitation));
    }
}
