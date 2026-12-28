<?php

declare(strict_types=1);

namespace App\Console\Commands;

use Illuminate\Console\Attributes\Description;
use Illuminate\Console\Attributes\Signature;
use Illuminate\Console\Command;
use Illuminate\Session\SessionManager;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Keyring\Contracts\SessionRegistry;

/**
 * Empties the session store, so every browser signs in again. The container runs it once, after it
 * imported the sign-in methods (server/docker/import-sign-in-methods.sh).
 */
#[Signature('app:clear-sessions')]
#[Description('Empty the session store, so everyone signs in again')]
class ClearSessions extends Command
{
    public function handle(SessionManager $session, SessionRegistry $registry): int
    {
        $driver = $session->getDefaultDriver();
        $connection = config('session.connection');
        match ($driver) {
            'database' => DB::connection(is_string($connection) ? $connection : null)
                ->table(config()->string('session.table'))->delete(),
            'file' => File::delete(File::files(config()->string('session.files'))),
            default => null,
        };
        if (! in_array($driver, ['database', 'file'], true)) {
            $this->error("Cannot empty the [{$driver}] session store. Set SESSION_DRIVER to database or file.");

            return self::FAILURE;
        }
        $registry->revokeEveryone();
        $this->info('Everyone is signed out.');

        return self::SUCCESS;
    }
}
