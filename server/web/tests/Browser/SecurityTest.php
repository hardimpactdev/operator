<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Support\Facades\Hash;
use Keyring\Models\Authenticator;

const BROWSER_PASSWORD = 'seven purple kettles hum';

beforeEach(fn () => config(['csp.enabled' => true]));

it('signs in with a password and an authenticator app', function (): void {
    $user = User::factory()->create(['email' => 'sam@example.com']);
    Authenticator::factory()->totp('JBSWY3DPEHPK3PXP')->established()->for($user, 'authenticatable')->create(['name' => 'My phone']);

    visit('/login')
        ->type('email', 'sam@example.com')
        ->type('password', 'password')
        ->click('[data-test="login-button"]')
        ->assertSee('Enter the code from My phone')
        ->assertSee('Trust this browser')
        ->type('#challenge-code', $this->totpCode('JBSWY3DPEHPK3PXP'))
        ->click('Continue')
        ->assertPathIs('/dashboard')
        ->assertNoJavaScriptErrors();
});

it('confirms it is you in a dialog, and changes nothing when you cancel', function (): void {
    $user = User::factory()->create();
    $this->actingAs($user);

    $page = visit('/settings/security')
        ->assertSee('Trusted and known browsers')
        ->type('#current_password', 'password')
        ->type('#password', BROWSER_PASSWORD)
        ->type('#password_confirmation', BROWSER_PASSWORD)
        ->click('[data-test="update-password-button"]')
        ->assertSee("Confirm it's you")
        ->click('Cancel')
        ->assertSee('You cancelled the confirmation, so nothing was changed.');
    expect(Hash::check('password', $user->fresh()->password))->toBeTrue();

    $page->type('#current_password', 'password')
        ->type('#password', BROWSER_PASSWORD)
        ->type('#password_confirmation', BROWSER_PASSWORD)
        ->click('[data-test="update-password-button"]')
        ->type('#challenge-password', 'password')
        ->click('Continue')
        ->assertSee('Your password has been changed.')
        ->assertNoJavaScriptErrors();
    expect(Hash::check(BROWSER_PASSWORD, $user->fresh()->password))->toBeTrue();
});

it('adds an authenticator app and shows its recovery codes', function (): void {
    $user = User::factory()->create();
    $this->actingAs($user);

    $page = visit('/settings/security')
        ->click('Add authenticator app')
        ->type('#totp-password', 'password')
        ->click('Continue')
        ->type('#challenge-password', 'password')
        ->click('[role="dialog"] button[type="submit"]')
        ->assertVisible('#totp-secret');
    $page->type('#totp-code', $this->totpCode($page->value('#totp-secret')))
        ->click('Turn on')
        ->assertSee('Save these recovery codes somewhere safe')
        ->assertNoJavaScriptErrors();
    expect($user->authenticators()->pluck('factor')->sort()->values()->all())->toBe(['recovery', 'totp']);
});

it('asks to confirm before it changes the email address or deletes the account', function (): void {
    $user = User::factory()->create(['email' => 'old@example.com']);
    $this->actingAs($user);

    visit('/settings/profile')
        ->type('#new-email', 'new@example.com')
        ->click('[data-test="update-email-button"]')
        ->type('#challenge-password', 'password')
        ->click('Continue')
        ->assertSee('Your address changes to new@example.com')
        ->assertNoJavaScriptErrors();
    expect($user->fresh()->email)->toBe('old@example.com');

    // Confirmed a moment ago, so this one goes through at once.
    visit('/settings/profile')
        ->click('[data-test="delete-user-button"]')
        ->click('[data-test="confirm-delete-user-button"]')
        ->assertPathIs('/login');
    $this->assertModelMissing($user);
});
