<?php

use App\Models\User;
use Illuminate\Support\Facades\Hash;

it('creates the administrator with a verified email and prints a password', function () {
    $this->artisan('app:user', ['email' => 'sam@example.com', '--name' => 'Nick'])
        ->expectsOutputToContain('Created sam@example.com.')
        ->assertSuccessful();

    $user = User::query()->where('email', 'sam@example.com')->firstOrFail();
    expect($user->name)->toBe('Nick')
        ->and($user->email_verified_at)->not->toBeNull();
});

it('gives an existing administrator a new password', function () {
    $user = User::factory()->create(['email' => 'sam@example.com', 'password' => 'old-password']);

    $this->artisan('app:user', ['email' => 'sam@example.com'])
        ->expectsOutputToContain('New password for sam@example.com.')
        ->assertSuccessful();

    expect(Hash::check('old-password', $user->refresh()->password))->toBeFalse();
});

it('refuses something that is not an email address', function () {
    $this->artisan('app:user', ['email' => 'nick'])->assertFailed();
});
