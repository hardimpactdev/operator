<?php

declare(strict_types=1);

use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;
use Laravel\Passkeys\Contracts\PasskeyUser;

test('security page is displayed', function () {
    $user = User::factory()->create();

    $response = $this
        ->actingAs($user->refresh())
        ->get('/settings/security');

    $response
        ->assertOk()
        ->assertInertia(fn (Assert $page) => $page
            ->component('settings/security')
            ->where('twoFactorEnabled', false)
            ->where('twoFactorPending', false)
            ->where('canManagePasskeys', true)
            ->where('passkeys', [])
            ->has('canManageTwoFactor')
            ->has('requiresConfirmation')
            ->has('passwordRules'));
});

test('users can manage passkeys', function () {
    $user = User::factory()->create();

    $this->assertInstanceOf(PasskeyUser::class, $user);
    $this->assertFalse($user->hasPasskeysEnabled());
    $this->assertCount(0, $user->passkeys);
});
