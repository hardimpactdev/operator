<?php

declare(strict_types=1);

use App\Actions\Teams\CreateTeam;
use App\Enums\TeamRole;
use App\Models\Device;
use App\Models\Team;
use App\Models\TeamInvitation;
use App\Models\User;
use App\Notifications\Teams\TeamInvitation as TeamInvitationMail;
use Illuminate\Auth\Notifications\VerifyEmail;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Notification;
use Inertia\Testing\AssertableInertia as Assert;

function teamWith(User $owner, string $name = 'Acme'): Team
{
    return app(CreateTeam::class)->handle($owner, $name);
}

function joinTeam(Team $team, User $user, TeamRole $role = TeamRole::Member): User
{
    $team->memberships()->create(['user_id' => $user->id, 'role' => $role]);
    $user->switchTeam($team);

    return $user;
}

function invite(Team $team, User $by, string $email, TeamRole $role = TeamRole::Member): TeamInvitation
{
    return $team->invitations()->create(['email' => $email, 'role' => $role, 'invited_by' => $by->id, 'expires_at' => now()->addDays(7)]);
}

/** The proof in the link of the invitation's email, read from the mail itself. */
function emailedProof(TeamInvitation $invitation): string
{
    $link = (new TeamInvitationMail($invitation))->toMail(new stdClass)->actionUrl;
    parse_str((string) parse_url($link, PHP_URL_QUERY), $query);

    return $query['proof'];
}

/** @return array<string, string> */
function invitedSignUp(TeamInvitation|string $invitation, string $email = 'tim@example.com', ?string $proof = null): array
{
    return [
        'name' => 'Tim', 'email' => $email, 'password' => 'a-long-password-1', 'password_confirmation' => 'a-long-password-1',
        'invitation' => $invitation instanceof TeamInvitation ? $invitation->code : $invitation,
        ...($proof === null ? [] : ['invitation_proof' => $proof]),
    ];
}

it('gives a new account its own personal team', function () {
    $this->post('/register', [
        'name' => 'Tim Bakker', 'email' => 'tim@example.com', 'password' => 'a-long-password-1', 'password_confirmation' => 'a-long-password-1',
    ])->assertRedirect();

    $user = User::where('email', 'tim@example.com')->firstOrFail();
    expect($user->currentTeam)->name->toBe('Tim Bakker')->is_personal->toBeTrue()
        ->and($user->ownsTeam($user->currentTeam))->toBeTrue()
        ->and($user->is_operator)->toBeFalse();
});

it('gives users without a team a personal team on their next request', function () {
    $user = User::factory()->create(['name' => 'Lotte Meijer']);
    $this->actingAs($user)->get('/dashboard')->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('Overview')->where('team.name', 'Lotte Meijer')->where('team.isPersonal', true));
});

it('creates a team, makes you its owner and switches to it', function () {
    $user = User::factory()->create();
    $this->actingAs($user)->post('/teams', ['name' => 'Acme'])->assertRedirect('/settings/team');

    expect($user->fresh()->currentTeam)->name->toBe('Acme')
        ->and($user->fresh()->teamRole($user->fresh()->currentTeam))->toBe(TeamRole::Owner);
});

it('switches only to your own teams', function () {
    $user = User::factory()->create();
    $mine = teamWith($user);
    $theirs = teamWith(User::factory()->create(), 'Elsewhere');
    $user->switchTeam($user->personalTeam() ?? teamWith($user, 'Personal'));

    $this->actingAs($user)->put("/teams/{$mine->slug}/current")->assertRedirect();
    expect($user->fresh()->current_team_id)->toBe($mine->id);
    $this->actingAs($user)->put("/teams/{$theirs->slug}/current")->assertForbidden();
});

it('shows the team settings with members, invitations and permissions', function () {
    $owner = User::factory()->create(['name' => 'Sam Rivera']);
    $team = teamWith($owner);
    joinTeam($team, User::factory()->create(['name' => 'Sanne Visser']), TeamRole::Admin);
    invite($team, $owner, 'tim@example.com');
    $owner->switchTeam($team);

    $this->actingAs($owner)->get('/settings/team')->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('settings/team')
            ->where('team.name', 'Acme')
            ->has('members', 2)
            ->where('members.0.role', 'owner')
            ->where('members.0.isYou', true)
            ->has('invitations', 1)
            ->where('invitations.0.email', 'tim@example.com')
            ->where('permissions.canDeleteTeam', true)
            ->where('canLeave', false));
});

it('lets owners rename the team but not members', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());

    $this->actingAs($member)->patch('/settings/team', ['name' => 'Renamed'])->assertForbidden();
    $owner->switchTeam($team);
    $this->actingAs($owner)->patch('/settings/team', ['name' => 'Renamed'])->assertRedirect();
    expect($team->fresh()->name)->toBe('Renamed');
});

it('sends, resends and cancels invitations', function () {
    Notification::fake();
    $owner = User::factory()->create();
    $team = teamWith($owner);

    // Dashboard's no-referrer policy leaves the last full-page URL in the session.
    $this->withSession(['_previous' => ['url' => url('/dashboard')]])->actingAs($owner)
        ->post('/settings/team/invitations', ['email' => 'tim@example.com', 'role' => 'member'])
        ->assertRedirect('/settings/team');
    $invitation = TeamInvitation::where('email', 'tim@example.com')->firstOrFail();
    expect($invitation->expires_at->isFuture())->toBeTrue();
    Notification::assertSentOnDemand(TeamInvitationMail::class, fn (TeamInvitationMail $mail, array $channels, object $to): bool => $to->routes['mail'] === 'tim@example.com'
        && $mail->toMail($to)->actionUrl === $invitation->emailedUrl());

    $this->actingAs($owner)->post('/settings/team/invitations', ['email' => 'tim@example.com', 'role' => 'member'])
        ->assertSessionHasErrors('email');
    $this->actingAs($owner)->post('/settings/team/invitations', ['email' => 'x@example.com', 'role' => 'owner'])
        ->assertSessionHasErrors('role');

    $invitation->update(['expires_at' => now()->addDay()]);
    $this->actingAs($owner)->post("/settings/team/invitations/{$invitation->code}/resend")->assertRedirect('/settings/team');
    expect($invitation->fresh()->expires_at->greaterThan(now()->addDays(6)))->toBeTrue();
    Notification::assertSentOnDemandTimes(TeamInvitationMail::class, 2);

    $this->actingAs($owner)->delete("/settings/team/invitations/{$invitation->code}")->assertRedirect('/settings/team');
    expect(TeamInvitation::count())->toBe(0);
});

it('does not let members invite', function () {
    $team = teamWith(User::factory()->create());
    $member = joinTeam($team, User::factory()->create());

    $this->actingAs($member)->post('/settings/team/invitations', ['email' => 'tim@example.com', 'role' => 'member'])->assertForbidden();
});

it('signs up from the emailed invitation into the team, with the email verified', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $invitation = invite($team, $owner, 'tim@example.com', TeamRole::Admin);

    $proof = emailedProof($invitation);
    $this->get($invitation->emailedUrl())->assertSuccessful()->assertHeader('Referrer-Policy', 'same-origin')
        ->assertInertia(fn (Assert $page) => $page->component('invitations/show')
            ->where('invitation.team', 'Acme')->where('invitation.valid', true)->where('signedInAs', null)->where('proof', $proof));

    $this->post('/register', invitedSignUp($invitation, proof: $proof))->assertRedirect();

    $tim = User::where('email', 'tim@example.com')->firstOrFail();
    expect($tim->hasVerifiedEmail())->toBeTrue()
        ->and($tim->current_team_id)->toBe($team->id)
        ->and($tim->teamRole($team))->toBe(TeamRole::Admin)
        ->and($tim->personalTeam())->not->toBeNull()
        ->and($invitation->fresh()->accepted_at)->not->toBeNull();

    // No verification email is needed, so the login page says to log in, and that works at once.
    $this->assertGuest();
    $this->get('/login')->assertInertia(fn (Assert $page) => $page->where('flash.joiningTeam', 'Acme'));
    $this->post('/login', ['email' => 'tim@example.com', 'password' => 'a-long-password-1'])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($tim);
});

it('does not say at sign-up that an invited address already has an account', function () {
    Notification::fake();
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $tim = User::factory()->create(['email' => 'tim@example.com']);
    $invitation = invite($team, $owner, 'tim@example.com');

    $this->post('/register', invitedSignUp($invitation, proof: emailedProof($invitation)))->assertRedirect('/login')->assertSessionHasNoErrors();

    $this->get('/login')->assertInertia(fn (Assert $page) => $page->where('flash.joiningTeam', 'Acme'));
    expect($tim->belongsToTeam($team))->toBeFalse()
        ->and($invitation->fresh()->accepted_at)->toBeNull();
});

it('refuses an invitation that expired, was used or never existed at sign-up', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $expired = invite($team, $owner, 'tim@example.com');
    $expired->update(['expires_at' => now()->subMinute()]);
    $used = invite($team, $owner, 'tim@example.com');
    $used->update(['accepted_at' => now()]);

    foreach ([$expired, $used] as $invitation) {
        $this->post('/register', invitedSignUp($invitation, proof: emailedProof($invitation)))->assertSessionHasErrors('email');
        $this->post('/register', invitedSignUp($invitation))->assertSessionHasErrors('email');
    }
    $this->post('/register', invitedSignUp('unknown'))->assertSessionHasErrors('email');
    expect(User::where('email', 'tim@example.com')->exists())->toBeFalse();
});

it('refuses an invitation for another email address at sign-up', function () {
    $owner = User::factory()->create();
    $invitation = invite(teamWith($owner), $owner, 'tim@example.com');

    $this->post('/register', invitedSignUp($invitation, 'eve@example.com', emailedProof($invitation)))->assertSessionHasErrors('email');
    $this->post('/register', invitedSignUp($invitation, 'eve@example.com'))->assertSessionHasErrors('email');
    expect(User::where('email', 'eve@example.com')->exists())->toBeFalse();
});

it('gives nothing to someone who signs up with what the team can see', function () {
    Notification::fake();
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());
    $invitation = invite($team, $owner, 'tim@example.com', TeamRole::Admin);
    $proof = emailedProof($invitation);

    // An ordinary member sees the address, the code and a link, and none of it holds the proof.
    $shown = $this->actingAs($member)->get('/settings/team')->assertSuccessful()->assertDontSee($proof)
        ->viewData('page')['props']['invitations'][0];
    expect($shown)->email->toBe('tim@example.com')->code->toBe($invitation->code)->url->not->toContain('proof');
    $this->actingAs($owner)->get('/settings/team')->assertDontSee($proof);
    $this->post('/logout');
    $this->get($shown['url'])->assertDontSee($proof)->assertInertia(fn (Assert $page) => $page->where('proof', null));
    $this->get($shown['url'].'?proof=guess')->assertInertia(fn (Assert $page) => $page->where('proof', null));

    // The proof of another invitation is no use either.
    $other = invite($team, $owner, 'other@example.com');
    $this->post('/register', invitedSignUp($shown['code'], $shown['email'], emailedProof($other)))->assertRedirect('/login')
        ->assertSessionMissing('joiningTeam');

    $tim = User::where('email', 'tim@example.com')->firstOrFail();
    expect($tim->hasVerifiedEmail())->toBeFalse()
        ->and($tim->belongsToTeam($team))->toBeFalse()
        ->and($tim->currentTeam->is_personal)->toBeTrue()
        ->and($invitation->fresh()->accepted_at)->toBeNull();
    Notification::assertSentTo($tim, VerifyEmail::class);
    $this->post('/login', ['email' => 'tim@example.com', 'password' => 'a-long-password-1'])->assertSessionHasErrors('email');
    $this->assertGuest();

    // Following the link sent to the mailbox proves it. Then the invitation can be accepted.
    $this->get(Notification::sent($tim, VerifyEmail::class)->sole()->toMail($tim)->actionUrl)->assertRedirect('/login');
    $this->post('/login', ['email' => 'tim@example.com', 'password' => 'a-long-password-1']);
    $this->assertAuthenticatedAs($tim);
    $this->post("/invitations/{$invitation->code}/accept")->assertRedirect('/dashboard');
    expect($tim->fresh())->current_team_id->toBe($team->id)
        ->and($tim->fresh()->teamRole($team))->toBe(TeamRole::Admin);
});

it('lets the invited user accept or decline, and nobody else', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $tim = User::factory()->create(['email' => 'tim@example.com']);
    $eve = User::factory()->create();
    $first = invite($team, $owner, 'tim@example.com');

    $this->actingAs($eve)->post("/invitations/{$first->code}/accept")->assertForbidden();
    $this->actingAs($tim)->post("/invitations/{$first->code}/accept")->assertRedirect('/dashboard');
    expect($tim->fresh()->current_team_id)->toBe($team->id);

    $other = teamWith($owner, 'Design studio');
    $second = invite($other, $owner, 'tim@example.com');
    $this->actingAs($tim)->delete("/invitations/{$second->code}")->assertRedirect('/dashboard');
    expect(TeamInvitation::find($second->id))->toBeNull()
        ->and($tim->fresh()->belongsToTeam($other))->toBeFalse();
});

it('changes roles and removes members, but never the owner', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());
    $owner->switchTeam($team);

    $this->actingAs($owner)->patch("/settings/team/members/{$member->id}", ['role' => 'admin'])->assertRedirect();
    expect($member->teamRole($team))->toBe(TeamRole::Admin);
    $this->actingAs($owner)->patch("/settings/team/members/{$owner->id}", ['role' => 'member'])->assertForbidden();
    $this->actingAs($owner)->delete("/settings/team/members/{$owner->id}")->assertForbidden();

    $this->actingAs($owner)->delete("/settings/team/members/{$member->id}")->assertRedirect();
    expect($member->fresh()->belongsToTeam($team))->toBeFalse()
        ->and($member->fresh()->current_team_id)->not->toBe($team->id);
});

it('lets members leave, but not the owner', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());

    $this->actingAs($member)->post('/settings/team/leave')->assertRedirect('/dashboard');
    expect($member->fresh()->belongsToTeam($team))->toBeFalse();
    $owner->switchTeam($team);
    $this->actingAs($owner)->post('/settings/team/leave')->assertForbidden();
});

it('deletes a team after its name is typed, moving members elsewhere', function () {
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());
    $owner->switchTeam($team);

    $this->actingAs($owner)->delete('/settings/team', ['name' => 'wrong'])->assertSessionHasErrors('name');
    $this->actingAs($owner)->delete('/settings/team', ['name' => 'Acme'])->assertRedirect('/dashboard');
    expect(Team::find($team->id))->toBeNull()
        ->and($member->fresh()->current_team_id)->not->toBe($team->id)
        ->and($owner->fresh()->current_team_id)->not->toBe($team->id);
});

it('keeps the engine pages for operators', function () {
    $this->actingAs(User::factory()->create())->get('/server')->assertForbidden();
    $this->actingAs(User::factory()->create())->get('/clients')->assertForbidden();
});

it('disconnects and revokes every active device when a team is deleted', function () {
    Http::fake(['*' => Http::response([], 200)]);
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin']);
    $owner = User::factory()->create();
    $team = teamWith($owner);
    $member = joinTeam($team, User::factory()->create());
    $owner->switchTeam($team);
    $devices = collect([$owner, $member])->map(fn (User $user) => Device::forceCreate([
        'user_id' => $user->id, 'team_id' => $team->id, 'name' => 'Mac',
        'platform' => 'mac', 'device_key' => 'key-'.$user->id, 'token_hash' => hash('sha256', 'token-'.$user->id),
    ]));
    $otherTeam = teamWith($owner, 'Other');
    $otherDevice = Device::forceCreate([
        'user_id' => $owner->id, 'team_id' => $otherTeam->id, 'name' => 'Other Mac',
        'platform' => 'mac', 'device_key' => 'other', 'token_hash' => hash('sha256', 'other'),
    ]);
    $owner->switchTeam($team);

    $this->actingAs($owner)->delete('/settings/team', ['name' => $team->name])->assertRedirect('/dashboard');

    foreach ($devices as $device) {
        Http::assertSent(fn ($request): bool => $request->url() === "http://engine.test/admin/devices/{$device->id}/disconnect"
            && $request->method() === 'POST');
        expect(Device::withTrashed()->findOrFail($device->id))->deleted_at->not->toBeNull()->token_hash->toBeNull();
    }
    Http::assertSentCount(2);
    expect($otherDevice->fresh())->not->toBeNull()->token_hash->not->toBeNull();
});
