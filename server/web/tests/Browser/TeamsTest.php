<?php

use App\Actions\Teams\CreateTeam;
use App\Enums\TeamRole;
use App\Models\User;

it('creates a team from the switcher and invites a member', function () {
    $this->actingAs(User::factory()->create(['name' => 'Sam Rivera']));

    visit('/dashboard')
        ->click('[data-test="team-switcher"]')
        ->click('New team')
        ->type('name', 'Acme')
        ->click('[data-test="create-team"]')
        ->assertPathIs('/settings/team')
        ->assertSee('Acme')
        ->click('[data-test="invite-member"]')
        ->type('email', 'tim@example.com')
        ->click('[data-test="send-invitation"]')
        ->assertPathIs('/settings/team')
        ->assertSee('Pending invitations')
        ->assertSee('tim@example.com')
        ->assertSee('Member · sent just now')
        ->assertNoJavaScriptErrors();
});

it('signs up from an invitation link into the team', function () {
    $owner = User::factory()->create(['name' => 'Sam Rivera']);
    $team = app(CreateTeam::class)->handle($owner, 'Acme');
    $invitation = $team->invitations()->create([
        'email' => 'tim@example.com', 'role' => TeamRole::Member, 'invited_by' => $owner->id, 'expires_at' => now()->addDays(7),
    ]);

    visit($invitation->emailedUrl())
        ->assertSee('Join Acme on Operator')
        ->assertSee('Sam Rivera invited you as member.')
        ->type('name', 'Tim Bakker')
        ->type('password', 'a-long-password-1')
        ->type('password_confirmation', 'a-long-password-1')
        ->click('[data-test="join-team"]')
        ->assertPathIs('/login')
        ->assertSee('Log in to start in Acme.')
        ->type('email', 'tim@example.com')
        ->type('password', 'a-long-password-1')
        ->click('[data-test="login-button"]')
        ->assertPathIs('/dashboard')
        ->assertSee('Acme')
        ->assertNoJavaScriptErrors();
});

it('asks for a verified address first when signing up from the copied link', function () {
    $owner = User::factory()->create();
    $team = app(CreateTeam::class)->handle($owner, 'Acme');
    $invitation = $team->invitations()->create([
        'email' => 'tim@example.com', 'role' => TeamRole::Member, 'invited_by' => $owner->id, 'expires_at' => now()->addDays(7),
    ]);

    visit("/invitations/{$invitation->code}")
        ->assertSee('We email you a link to verify your address first.')
        ->type('name', 'Tim Bakker')
        ->type('password', 'a-long-password-1')
        ->type('password_confirmation', 'a-long-password-1')
        ->click('[data-test="join-team"]')
        ->assertPathIs('/login')
        ->assertSee('emailed that address with what to do next')
        ->assertNoJavaScriptErrors();
    expect(User::where('email', 'tim@example.com')->sole()->hasVerifiedEmail())->toBeFalse();
});

it('lets the owner invite members to their personal team', function () {
    $this->actingAs(User::factory()->operator()->create(['name' => 'Nick']));
    $this->get('/dashboard')->assertSuccessful();

    visit('/settings/team')
        ->click('[data-test="invite-member"]')
        ->type('email', 'member@example.com')
        ->click('[data-test="send-invitation"]')
        ->assertSee('Pending invitations')
        ->assertSee('member@example.com')
        ->assertNoJavaScriptErrors();
});
