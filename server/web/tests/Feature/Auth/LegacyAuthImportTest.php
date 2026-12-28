<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Encryption\Encrypter;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Keyring\Models\Authenticator;
use Keyring\Testing\VirtualAuthenticator;
use Tests\Feature\Auth\LegacySignInMethods;

const LEGACY_SECRET = 'JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP';

/** @param  list<string>|null  $codes */
function legacyAppUser(?array $codes = null, bool $confirmed = true): User
{
    $user = User::factory()->create();
    DB::table('users')->where('id', $user->id)->update(
        LegacySignInMethods::authenticatorApp(LEGACY_SECRET, $codes ?? LegacySignInMethods::recoveryCodes(), $confirmed),
    );

    return $user;
}

function legacyPasskeyUser(VirtualAuthenticator $key): User
{
    $user = User::factory()->create();
    DB::table('passkeys')->insert(LegacySignInMethods::passkey($user->id, $key));

    return $user;
}

/** @return array{int, string} The exit code and the report. */
function importLegacy(string $options = ''): array
{
    $exit = Artisan::call('keyring:import fortify --fortify-confirm=on '.$options);

    return [$exit, Artisan::output()];
}

/** @return array{list<object>, list<object>} */
function legacyData(): array
{
    return [
        DB::table('users')->orderBy('id')->get(['id', 'password', 'two_factor_secret', 'two_factor_recovery_codes', 'two_factor_confirmed_at'])->all(),
        DB::table('passkeys')->orderBy('id')->get()->all(),
    ];
}

function signInWithPassword(User $user): void
{
    test()->post('/login', ['email' => $user->email, 'password' => 'password'])
        ->assertRedirect(route('keyring.login.challenge'));
    test()->assertGuest();
}

it('signs in with an imported authenticator app, recovery code and ES256 passkey', function (): void {
    $codes = LegacySignInMethods::recoveryCodes();
    $app = legacyAppUser($codes);
    $key = new VirtualAuthenticator;
    $passkey = legacyPasskeyUser($key);
    $before = legacyData();

    [$exit, $report] = importLegacy();

    expect($exit)->toBe(0)
        ->and($report)->not->toContain('will be refused at sign in')
        ->and($app->authenticators()->pluck('factor')->sort()->values()->all())->toBe(['recovery', 'totp'])
        ->and($passkey->authenticators()->pluck('name', 'factor')->all())->toBe(['passkey' => 'Old laptop'])
        ->and(legacyData())->toEqual($before);

    // The password alone does not sign the user in; the app's code after it does.
    signInWithPassword($app);
    $this->get('/dashboard')->assertRedirect(route('login'));
    $this->post(route('keyring.login.verify', 'totp'), ['code' => '000000'])->assertSessionHasErrors('code');
    $this->assertGuest();
    $this->post(route('keyring.login.verify', 'totp'), ['code' => $this->totpCode(LEGACY_SECRET)])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($app);
    $this->post('/logout');

    // A recovery code, typed as it was shown, works once.
    signInWithPassword($app);
    $this->post(route('keyring.login.verify', 'recovery'), ['code' => $codes[0]])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($app);
    $this->post('/logout');
    signInWithPassword($app);
    $this->post(route('keyring.login.verify', 'recovery'), ['code' => $codes[0]])->assertSessionHasErrors('code');
    $this->assertGuest();
    $this->flushSession();

    $options = $this->getJson(route('keyring.login.options', 'passkey'))->assertOk()->json('options');
    $this->post(route('keyring.login.factor', 'passkey'), ['credential' => $key->assert($options)])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($passkey);

    expect(legacyData())->toEqual($before);
});

it('names an RS256 passkey as refused on the first run only', function (): void {
    $user = legacyPasskeyUser(VirtualAuthenticator::rsa());

    [$exit, $report] = importLegacy();
    expect($exit)->toBe(0)
        ->and($report)->toContain('1 imported passkey signing with RS256 will be refused at sign in')
        ->and($report)->toContain("User {$user->id}.")
        ->and($user->authenticators()->count())->toBe(1);

    // The trap the container's start script guards against (tests/Feature/ContainerStartTest.php).
    [$exit, $report] = importLegacy();
    expect($exit)->toBe(0)
        ->and($report)->not->toContain('will be refused at sign in')
        ->and($user->authenticators()->count())->toBe(1);
});

it('writes nothing on a dry run', function (): void {
    legacyAppUser();
    legacyPasskeyUser(new VirtualAuthenticator);
    $before = legacyData();

    [$exit, $report] = importLegacy('--dry-run');

    expect($exit)->toBe(0)
        ->and($report)->toContain('Dry run: nothing was written.')
        ->and(Authenticator::query()->count())->toBe(0)
        ->and(legacyData())->toEqual($before);
});

it('fails on a secret it cannot decrypt and still challenges that user', function (): void {
    $user = legacyAppUser();
    $other = new Encrypter(random_bytes(32), 'AES-256-CBC');
    DB::table('users')->where('id', $user->id)->update(['two_factor_secret' => $other->encrypt(LEGACY_SECRET)]);

    [$exit, $report] = importLegacy();
    expect($exit)->not->toBe(0)
        ->and($report)->toContain("Failed user {$user->id}");

    signInWithPassword($user);
    $this->post(route('keyring.login.verify', 'totp'), ['code' => $this->totpCode(LEGACY_SECRET)]);
    $this->assertGuest();
});

it('skips a secret that was never confirmed, which was never asked for either', function (): void {
    $user = legacyAppUser(confirmed: false);

    [$exit, $report] = importLegacy();

    expect($exit)->toBe(0)
        ->and($report)->toContain("Skipped user {$user->id}: its secret was never confirmed")
        ->and($user->authenticators()->count())->toBe(0);
});

it('never shows the legacy secrets to the browser', function (): void {
    $user = legacyAppUser()->fresh();

    expect($user->toArray())->not->toHaveKeys(['two_factor_secret', 'two_factor_recovery_codes', 'password']);
    $this->actingAs($user)->get('/settings/profile')->assertOk()
        ->assertDontSee('two_factor_secret')->assertDontSee('two_factor_recovery_codes');
});
