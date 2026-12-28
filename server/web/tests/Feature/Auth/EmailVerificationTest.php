<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Auth\Events\Verified;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\URL;

function verificationLink(User $user, ?string $email = null): string
{
    // Keyring signs its links without the host.
    return URL::temporarySignedRoute('verification.verify', now()->addHour(), ['id' => $user->id, 'hash' => sha1($email ?? $user->email)], absolute: false);
}

it('refuses an unverified user with the right password', function (): void {
    $this->post('/login', ['email' => User::factory()->unverified()->create()->email, 'password' => 'password'])->assertSessionHasErrors('email');

    $this->assertGuest();
});

it('verifies the address by following the link and signing in', function (): void {
    $user = User::factory()->unverified()->create();
    Event::fake([Verified::class]);

    $this->get(verificationLink($user))->assertRedirect(route('login'))->assertSessionHas('status', 'sign-in-to-verify');
    // Opening the link, as a mail scanner does, proves nothing yet.
    expect($user->fresh()->hasVerifiedEmail())->toBeFalse();

    $this->post('/login', ['email' => $user->email, 'password' => 'password']);
    $this->assertAuthenticatedAs($user);
    $this->get(verificationLink($user))->assertRedirect('/dashboard');
    expect($user->fresh()->hasVerifiedEmail())->toBeTrue();
    Event::assertDispatched(Verified::class);
});

it('does not verify with a link for another address', function (): void {
    $user = User::factory()->unverified()->create();

    $this->get(verificationLink($user, 'wrong@example.com'));
    $this->post('/login', ['email' => $user->email, 'password' => 'password']);

    $this->assertGuest();
    expect($user->fresh()->hasVerifiedEmail())->toBeFalse();
});
