<?php

use App\Models\User;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Http;
use Keyring\Models\Authenticator;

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

it('signs the operator out everywhere, and the printed password works', function () {
    $user = User::factory()->create(['email' => 'sam@example.com']);
    $this->post('/login', ['email' => 'sam@example.com', 'password' => 'password', 'remember' => true])->assertRedirect('/dashboard');
    $rememberToken = $user->fresh()->remember_token;
    $this->get('/dashboard')->assertOk();

    Artisan::call('app:user', ['email' => 'Sam@Example.com']);
    $password = str(Artisan::output())->trim()->explode("\n")->last();

    expect($user->fresh())->is_operator->toBeTrue()->remember_token->not->toBe($rememberToken)
        ->and(User::query()->count())->toBe(1)
        ->and(DB::table('keyring_sessions')->whereNull('revoked_at')->count())->toBe(0);
    auth()->forgetGuards();
    $this->get('/dashboard')->assertRedirect(route('login'));

    $this->post('/login', ['email' => 'sam@example.com', 'password' => $password])->assertRedirect('/dashboard');
    Http::fake(['*' => Http::failedConnection()]);
    $this->get('/server')->assertOk();
});

it('leaves a second factor in place', function () {
    $user = User::factory()->create(['email' => 'sam@example.com']);
    Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();

    Artisan::call('app:user', ['email' => 'sam@example.com']);
    $password = str(Artisan::output())->trim()->explode("\n")->last();

    $this->post('/login', ['email' => 'sam@example.com', 'password' => $password])->assertRedirect(route('keyring.login.challenge'));
    $this->assertGuest();
});
