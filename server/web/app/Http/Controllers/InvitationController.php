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
use Symfony\Component\HttpFoundation\Response as SymfonyResponse;

/**
 * An invitation link: guests sign up (the email is the invited one) or log in; signed-in users
 * with the invited email accept or decline. The link in the email also carries a proof, with which
 * signing up verifies the address and joins the team at once (CreateNewUser).
 */
class InvitationController extends Controller
{
    public function show(Request $request, TeamInvitation $invitation): SymfonyResponse
    {
        $invitation->load('team', 'inviter');
        $user = $request->user();
        $proof = $request->query('proof');

        $response = Inertia::render('invitations/show', [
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
            // From this request's own link, so only the invitation's email has it.
            'proof' => $invitation->isProvenBy($proof) ? $proof : null,
        ])->toResponse($request);
        $response->headers->set('Cache-Control', 'no-store');
        $response->headers->set('Referrer-Policy', 'same-origin');

        return $response;
    }

    public function accept(Request $request, TeamInvitation $invitation): RedirectResponse
    {
        $user = TeamSettings::user($request);
        if (! $invitation->isPending() || ! $user->hasVerifiedEmail() || strtolower($user->email) !== strtolower($invitation->email)) {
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
