<?php

declare(strict_types=1);

use App\Http\Middleware\RequireSensitiveActionConfirmation;
use App\Models\User;
use Illuminate\Support\Facades\Route;
use Laravel\Fortify\RecoveryCode;

function registerSensitiveActionTestRoute(): void
{
    Route::middleware(['web', 'auth', RequireSensitiveActionConfirmation::class])
        ->get('/_test/sensitive-action', fn () => response()->json(['ok' => true]));
}

test('users without two factor authentication fall back to password confirmation', function () {
    $user = User::factory()->create();

    registerSensitiveActionTestRoute();

    $response = $this
        ->actingAs($user)
        ->getJson('/_test/sensitive-action');

    $response
        ->assertStatus(423)
        ->assertJson(['message' => 'Password confirmation required.']);
});

test('users with two factor authentication must confirm an otp code', function () {
    $user = User::factory()->create([
        'two_factor_secret' => encrypt('test-secret'),
        'two_factor_recovery_codes' => encrypt(json_encode([RecoveryCode::generate()])),
        'two_factor_confirmed_at' => now(),
    ]);

    registerSensitiveActionTestRoute();

    $response = $this
        ->actingAs($user)
        ->getJson('/_test/sensitive-action');

    $response
        ->assertStatus(423)
        ->assertJson(['message' => 'Two factor authentication required.']);
});

test('passkey registration options fall back to password confirmation without two factor authentication', function () {
    $user = User::factory()->create();

    $response = $this
        ->actingAs($user)
        ->getJson('/user/passkeys/options');

    $response
        ->assertStatus(423)
        ->assertJson(['message' => 'Password confirmation required.']);
});

test('passkey registration options require otp confirmation with two factor authentication', function () {
    $user = User::factory()->create([
        'two_factor_secret' => encrypt('test-secret'),
        'two_factor_recovery_codes' => encrypt(json_encode([RecoveryCode::generate()])),
        'two_factor_confirmed_at' => now(),
    ]);

    $response = $this
        ->actingAs($user)
        ->getJson('/user/passkeys/options');

    $response
        ->assertStatus(423)
        ->assertJson(['message' => 'Two factor authentication required.']);
});

test('users with recent two factor confirmation can continue', function () {
    $user = User::factory()->create([
        'two_factor_secret' => encrypt('test-secret'),
        'two_factor_recovery_codes' => encrypt(json_encode([RecoveryCode::generate()])),
        'two_factor_confirmed_at' => now(),
    ]);

    registerSensitiveActionTestRoute();

    $response = $this
        ->actingAs($user)
        ->withSession(['auth.two_factor_confirmed_at' => now()->unix()])
        ->getJson('/_test/sensitive-action');

    $response
        ->assertOk()
        ->assertJson(['ok' => true]);
});
