<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Auth\Notifications\ResetPassword;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Notification;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Models\Authenticator;

const RESET_PASSWORD = 'seven purple kettles hum';

beforeEach(fn () => Notification::fake());

function resetToken(User $user): string
{
    test()->post('/forgot-password', ['email' => $user->email])->assertSessionHas('status', 'reset-link-sent');

    return Notification::sent($user, ResetPassword::class)->sole()->token;
}

function resetPassword(User $user, string $token, string $password = RESET_PASSWORD)
{
    return test()->post('/reset-password', ['token' => $token, 'email' => $user->email, 'password' => $password, 'password_confirmation' => $password]);
}

it('renders the pages', function (): void {
    $user = User::factory()->create();

    $this->get('/forgot-password')->assertOk()->assertInertia(fn (Assert $page) => $page->component('auth/forgot-password'));
    $this->get(route('password.reset', ['token' => resetToken($user), 'email' => $user->email]))->assertOk()
        ->assertInertia(fn (Assert $page) => $page->component('auth/reset-password')->where('email', $user->email));
});

it('resets the password without signing in, and verifies the address', function (): void {
    $user = User::factory()->unverified()->create();

    resetPassword($user, resetToken($user))->assertSessionHasNoErrors()->assertRedirect(route('login'));

    $this->assertGuest();
    expect(Hash::check(RESET_PASSWORD, $user->fresh()->password))->toBeTrue()
        ->and($user->fresh()->hasVerifiedEmail())->toBeTrue();
});

it('keeps asking for the second factor after a reset', function (): void {
    $user = User::factory()->create();
    Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();

    resetPassword($user, resetToken($user))->assertSessionHasNoErrors();
    $this->post('/login', ['email' => $user->email, 'password' => RESET_PASSWORD])->assertRedirect(route('keyring.login.challenge'));

    $this->assertGuest();
});

it('refuses a wrong token and a short password', function (): void {
    $user = User::factory()->create();

    resetPassword($user, 'wrong')->assertSessionHasErrors('email');
    resetPassword($user, resetToken($user), 'too-short')->assertSessionHasErrors('password');

    expect(Hash::check('password', $user->fresh()->password))->toBeTrue();
});

it('answers the same for an unknown address', function (): void {
    $this->post('/forgot-password', ['email' => 'nobody@example.com'])->assertSessionHas('status', 'reset-link-sent')->assertSessionHasNoErrors();

    Notification::assertNothingSent();
});
