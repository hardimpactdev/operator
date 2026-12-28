<?php

declare(strict_types=1);

use Illuminate\Process\ProcessResult;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Illuminate\Support\Facades\Process;
use Illuminate\Support\Str;
use Keyring\Testing\VirtualAuthenticator;
use Tests\Feature\Auth\LegacySignInMethods;

/*
 * Runs the image's real start script (server/docker/entrypoint.sh) on a data volume in a temporary
 * folder. Only the servers are stubs: `frankenphp` and `python` write down that they started.
 */

beforeEach(function (): void {
    $this->root = sys_get_temp_dir().'/operator-start-'.Str::random(12);
    $this->web = $this->root.'/data/web';
    File::makeDirectory($this->web, recursive: true);
    File::makeDirectory($this->root.'/bin');
    File::makeDirectory($this->root.'/app');
    foreach (['entrypoint.sh', 'environment.sh', 'import-sign-in-methods.sh', 'prune-devices.sh'] as $script) {
        File::copy(base_path('../docker/'.$script), $this->root.'/app/'.$script);
    }
    symlink(base_path(), $this->root.'/app/web');
    File::put($this->web.'/app-key', config('app.key'));
    File::put($this->web.'/database.sqlite', '');

    $calls = $this->root.'/calls';
    File::put($calls, '');
    // `optimize` would cache the test's settings in this checkout, and the daily job is not under test.
    $stubs = [
        'php' => 'echo "$*" >> '.$calls."\ncase \"\$2\" in optimize|devices:prune|keyring:prune) exit 0 ;; esac\nexec ".PHP_BINARY.' "$@"',
        'python' => 'if [ "$1" = -m ]; then echo engine >> '.$calls.'; exec sleep 20; fi',
        'frankenphp' => 'echo web-server >> '.$calls,
    ];
    foreach ($stubs as $name => $body) {
        File::put($this->root.'/bin/'.$name, "#!/bin/bash\n{$body}\n");
        chmod($this->root.'/bin/'.$name, 0755);
    }

    config(['database.connections.volume' => ['driver' => 'sqlite', 'database' => $this->web.'/database.sqlite', 'foreign_key_constraints' => true]]);
});

afterEach(function (): void {
    DB::purge('volume');
    File::deleteDirectory($this->root);
});

/** @param  list<string>  $command */
function inContainer(array $command): ProcessResult
{
    return Process::path(base_path())->timeout(60)->env([
        'PATH' => test()->root.'/bin:'.getenv('PATH'),
        'OPERATOR_SERVER_DATA' => test()->root.'/data',
        'APP_ENV' => 'production', 'APP_DEBUG' => 'false', 'LOG_CHANNEL' => 'stderr',
        'APP_KEY' => config('app.key'),
        'APP_CONFIG_CACHE' => test()->root.'/no-config-cache.php',
        'LARAVEL_STORAGE_PATH' => test()->web.'/storage',
        'DB_CONNECTION' => 'sqlite', 'DB_URL' => '', 'DB_DATABASE' => test()->web.'/database.sqlite',
        'SESSION_DRIVER' => 'database', 'CACHE_STORE' => 'file', 'QUEUE_CONNECTION' => 'sync', 'MAIL_MAILER' => 'log',
    ])->run($command);
}

function startContainer(): ProcessResult
{
    File::put(test()->root.'/calls', '');

    return inContainer(['bash', test()->root.'/app/entrypoint.sh']);
}

/** The volume as the release before Keyring left it: its tables, and nothing of Keyring. */
function legacyVolume(): void
{
    $old = array_filter(File::glob(database_path('migrations/*.php')), fn (string $path): bool => ! str_contains($path, '/2026_12_28_'));
    File::makeDirectory(test()->web.'/storage/framework/views', recursive: true, force: true);
    inContainer(['php', 'artisan', 'migrate', '--force', '--realpath', ...array_map(fn (string $path): string => '--path='.$path, array_values($old))])->throw();
}

/** @param  array<string, mixed>  $columns */
function volumeUser(string $email, array $columns = []): int
{
    return DB::connection('volume')->table('users')->insertGetId([
        'name' => 'Sam', 'email' => $email, 'password' => bcrypt('password'), 'email_verified_at' => now(), ...$columns,
    ]);
}

function volumePasskey(int $userId, VirtualAuthenticator $key): void
{
    DB::connection('volume')->table('passkeys')->insert(LegacySignInMethods::passkey($userId, $key));
}

/** @return list<string> */
function startCalls(): array
{
    return File::lines(test()->root.'/calls')->filter()->values()->all();
}

function expectStopped(ProcessResult $start, string $reason): void
{
    expect($start->exitCode())->not->toBe(0)
        ->and($start->errorOutput())->toContain('The web UI did not start: ')->toContain($reason)->toContain('Nobody can sign in')
        ->and(startCalls())->not->toContain('web-server')->not->toContain('engine')
        ->and(test()->web.'/sign-in-methods-imported')->not->toBeFile()
        ->and(test()->web.'/sign-in-import/dry-run.txt')->toBeFile();
}

it('imports the old sign-in methods once, signs everyone out and starts', function (): void {
    legacyVolume();
    $volume = DB::connection('volume');
    $app = volumeUser('app@example.com', LegacySignInMethods::authenticatorApp('JBSWY3DPEHPK3PXP', LegacySignInMethods::recoveryCodes()));
    volumeUser('unfinished@example.com', LegacySignInMethods::authenticatorApp('JBSWY3DPEHPK3PXP', LegacySignInMethods::recoveryCodes(), confirmed: false));
    $passkey = volumeUser('passkey@example.com');
    volumePasskey($passkey, new VirtualAuthenticator);
    $team = $volume->table('teams')->insertGetId(['name' => 'Acme', 'slug' => 'acme', 'is_personal' => false]);
    $volume->table('devices')->insert(['user_id' => $app, 'team_id' => $team, 'name' => 'Mac', 'platform' => 'mac', 'device_key' => 'key', 'token_hash' => hash('sha256', 'token')]);
    $volume->table('sessions')->insert(['id' => 'old', 'user_id' => $app, 'payload' => '', 'last_activity' => now()->getTimestamp()]);

    $start = startContainer();

    expect($start->exitCode())->toBe(0, $start->output().$start->errorOutput())
        ->and(startCalls())->toContain('web-server')
        ->and($volume->table('keyring_authenticators')->orderBy('factor')->pluck('authenticatable_id', 'factor')->all())
        ->toEqual(['passkey' => $passkey, 'recovery' => $app, 'totp' => $app])
        ->and($volume->table('sessions')->count())->toBe(0)
        ->and($this->web.'/sign-in-methods-imported')->toBeFile()
        ->and(File::get($this->web.'/sign-in-import/dry-run.txt'))->toContain('Dry run: nothing was written.')
        ->and(File::get($this->web.'/sign-in-import/import.txt'))->toContain('its secret was never confirmed');

    // The migrations rebuild `users`, which other tables refer to. Nothing went with it.
    expect($volume->table('users')->count())->toBe(3)
        ->and($volume->table('passkeys')->count())->toBe(1)
        ->and($volume->table('devices')->value('token_hash'))->toBe(hash('sha256', 'token'));

    // The import comes after the migrations and before the servers.
    $order = array_map(fn (string $call): string => Str::of($call)->after('artisan ')->before(' ')->toString(), startCalls());
    expect(array_slice($order, 0, 5))->toBe(['migrate', 'keyring:import', 'keyring:import', 'app:clear-sessions', 'optimize']);
})->onlyOnLinux();

it('never imports again, also after a user removed their last sign-in method', function (): void {
    legacyVolume();
    $user = volumeUser('passkey@example.com');
    volumePasskey($user, new VirtualAuthenticator);
    expect(startContainer()->exitCode())->toBe(0);
    $volume = DB::connection('volume');
    $volume->table('keyring_authenticators')->delete();
    $volume->table('sessions')->insert(['id' => 'new', 'user_id' => $user, 'payload' => '', 'last_activity' => now()->getTimestamp()]);

    expect(startContainer()->exitCode())->toBe(0)
        ->and(startCalls())->toContain('web-server')
        ->and(implode("\n", startCalls()))->not->toContain('keyring:import')->not->toContain('app:clear-sessions')
        ->and($volume->table('keyring_authenticators')->count())->toBe(0)
        ->and($volume->table('sessions')->count())->toBe(1);
})->onlyOnLinux();

it('starts with an empty database', function (): void {
    expect(startContainer()->exitCode())->toBe(0)
        ->and(startCalls())->toContain('web-server')
        ->and($this->web.'/sign-in-methods-imported')->toBeFile();
})->onlyOnLinux();

it('stops the start when the import fails', function (): void {
    legacyVolume();
    volumeUser('app@example.com', [
        ...LegacySignInMethods::authenticatorApp('JBSWY3DPEHPK3PXP', LegacySignInMethods::recoveryCodes()),
        'two_factor_secret' => 'not encrypted with this key',
    ]);

    expectStopped(startContainer(), 'the import of sign-in methods failed');
})->onlyOnLinux();

it('stops the start when the import skips something that was in use', function (): void {
    legacyVolume();
    volumeUser('app@example.com', LegacySignInMethods::authenticatorApp('JBSWY3DPEHPK3PXP', ['short-code']));

    expectStopped(startContainer(), 'skipped sign-in methods it should not skip');
    expect(DB::connection('volume')->table('keyring_authenticators')->count())->toBe(0);
})->onlyOnLinux();

it('stops every start while a passkey would be refused', function (): void {
    legacyVolume();
    volumePasskey(volumeUser('hello@example.com'), VirtualAuthenticator::rsa());

    // Docker starts the container again; the import would no longer name the passkey if it had run.
    foreach (range(1, 2) as $attempt) {
        expectStopped(startContainer(), 'some passkeys will be refused at sign in');
        expect(DB::connection('volume')->table('keyring_authenticators')->count())->toBe(0);
    }
})->onlyOnLinux();

it('stops the start when the old sessions cannot be cleared', function (): void {
    $script = $this->root.'/app/import-sign-in-methods.sh';
    File::put($script, str_replace('php artisan app:clear-sessions', 'SESSION_DRIVER=cookie php artisan app:clear-sessions', File::get($script)));

    expectStopped(startContainer(), 'the old sessions could not be cleared');
})->onlyOnLinux();
