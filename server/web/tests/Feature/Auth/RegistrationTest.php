<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Auth\Notifications\VerifyEmail;
use Illuminate\Support\Facades\Notification;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Notifications\AlreadyRegistered;

beforeEach(fn () => Notification::fake());

/** @param  array<string, string>  $extra */
function register(string $email, string $password = 'seven purple kettles hum', array $extra = [])
{
    return test()->post('/register', ['name' => 'Grace Hopper', 'email' => $email, 'password' => $password, 'password_confirmation' => $password, ...$extra]);
}

it('renders the page', function (): void {
    $this->get('/register')->assertOk()->assertInertia(fn (Assert $page) => $page->component('auth/register'));
});

it('emails a new user a verification link and does not sign them in', function (): void {
    register('New@Example.com')->assertRedirect(route('login'))->assertSessionHas('status', 'registration-received');

    $this->assertGuest();
    $user = User::query()->where('email', 'new@example.com')->sole();
    expect($user->hasVerifiedEmail())->toBeFalse();
    Notification::assertSentTo($user, VerifyEmail::class);
});

it('answers the same for an address that has an account', function (): void {
    $user = User::factory()->create(['email' => 'taken@example.com']);

    register('taken@example.com')->assertRedirect(route('login'))->assertSessionHasNoErrors()->assertSessionHas('status', 'registration-received');

    expect(User::query()->count())->toBe(1)->and($user->fresh()->name)->toBe($user->name);
    Notification::assertSentOnDemand(AlreadyRegistered::class);
});

it('refuses a password of fewer than 15 characters', function (): void {
    register('new@example.com', 'fourteen-chars')->assertSessionHasErrors('password');

    expect(User::query()->count())->toBe(0);
});
