<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Models\TeamInvitation;
use App\Models\User;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Inertia\Inertia;
use Inertia\Response;

/**
 * An invitation link: guests sign up (the email is the invited one) or log in; signed-in users
 * with the invited email accept or decline.
 */
class InvitationController extends Controller
{
    public function show(Request $request, TeamInvitation $invitation): Response
    {
        $invitation->load('team', 'inviter');
        $user = $request->user();

        return Inertia::render('invitations/show', [
            'invitation' => [
                'code' => $invitation->code,
                'email' => $invitation->email,
                'team' => $invitation->team->name,
                'invitedBy' => $invitation->inviter->name,
                'roleLabel' => $invitation->role->label(),
                'valid' => $invitation->isPending(),
            ],
            'signedInAs' => $user instanceof User ? $user->email : null,
            'emailMatches' => $user instanceof User && strtolower($user->email) === strtolower($invitation->email),
        ]);
    }

    public function accept(Request $request, TeamInvitation $invitation): RedirectResponse
    {
        $user = TeamSettings::user($request);
        if (! $invitation->isPending() || strtolower($user->email) !== strtolower($invitation->email)) {
            abort(403);
        }
        $invitation->load('team');
        DB::transaction(function () use ($user, $invitation): void {
            $invitation->team->memberships()->firstOrCreate(['user_id' => $user->id], ['role' => $invitation->role]);
            $invitation->update(['accepted_at' => now()]);
            $user->switchTeam($invitation->team);
        });

        return to_route('dashboard')->with('toast', ['type' => 'success', 'message' => "You joined {$invitation->team->name}."]);
    }

    public function decline(Request $request, TeamInvitation $invitation): RedirectResponse
    {
        $user = TeamSettings::user($request);
        if (strtolower($user->email) !== strtolower($invitation->email)) {
            abort(403);
        }
        $invitation->delete();

        return to_route('dashboard')->with('toast', ['type' => 'success', 'message' => 'Invitation declined.']);
    }
}
