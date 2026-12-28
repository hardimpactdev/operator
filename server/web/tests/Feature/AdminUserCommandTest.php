<?php

use App\Console\Commands\AdminUser;
use App\Models\User;
use Illuminate\Console\Attributes\Signature;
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
    // A refused login goes back to the last page, which is the dashboard too.
    $this->assertAuthenticatedAs($user);
    Http::fake(['*' => Http::failedConnection()]);
    $this->get('/server')->assertOk();
});

it('prints the password exactly as it saved it', function (string $password) {
    $command = new #[Signature('app:user {email} {--name=Admin}')] class extends AdminUser
    {
        public string $next = '';

        protected function newPassword(): string
        {
            return $this->next;
        }
    };
    $command->next = $password;
    Artisan::registerCommand($command);

    Artisan::call('app:user', ['email' => 'sam@example.com']);

    expect(explode("\n", rtrim(Artisan::output(), "\n")))->toBe(['Created sam@example.com.', $password])
        ->and(Hash::check($password, User::query()->sole()->password))->toBeTrue();
})->with(['escaped bracket' => 'sWilgZ|we8o)[v5A.Cgj\\<mG', 'tag' => 'a<info>b</info>c<fg=red>d</>1', 'trailing backslash' => 'abcdefghij1234567890<>\\']);

it('leaves a second factor in place', function () {
    $user = User::factory()->create(['email' => 'sam@example.com']);
    Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();

    Artisan::call('app:user', ['email' => 'sam@example.com']);
    $password = str(Artisan::output())->trim()->explode("\n")->last();

    $this->post('/login', ['email' => 'sam@example.com', 'password' => $password])->assertRedirect(route('keyring.login.challenge'));
    $this->assertGuest();
});
