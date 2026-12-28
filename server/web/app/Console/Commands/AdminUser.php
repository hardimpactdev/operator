<?php

declare(strict_types=1);

namespace App\Console\Commands;

use App\Models\User;
use Illuminate\Console\Attributes\Description;
use Illuminate\Console\Attributes\Signature;
use Illuminate\Console\Command;
use Illuminate\Support\Str;
use Keyring\Facades\Keyring;
use Keyring\Risk\RiskLocks;
use Keyring\Sessions\Sessions;
use Keyring\Support\Throttle;
use Symfony\Component\Console\Output\OutputInterface;

/**
 * The platform's operator: creates the user (or gives an existing one a new password and signs them
 * out everywhere) and makes them an operator, who sees the engine, its GPUs and its clients. The
 * email counts as verified; the first request gives a new user a personal team. Prints the password
 * once. A second factor stays: the new password alone does not sign such a user in.
 */
#[Signature('app:user {email : The login email} {--name=Admin : The display name}')]
#[Description('Create an operator, or reset their password, and print the password')]
class AdminUser extends Command
{
    public function handle(Sessions $sessions, RiskLocks $locks, Throttle $throttle): int
    {
        // Sign-in looks addresses up in lowercase, so store them that way.
        $argument = $this->argument('email');
        $email = Keyring::normalizeUsername(is_string($argument) ? $argument : '');
        if (filter_var($email, FILTER_VALIDATE_EMAIL) === false) {
            $this->error("Not an email address: {$email}");

            return self::FAILURE;
        }

        $password = $this->newPassword();
        $user = User::query()->whereRaw('LOWER(email) = ?', [$email])->first() ?? new User(['name' => $this->option('name')]);
        $created = ! $user->exists;
        $user->forceFill([
            'email' => $email,
            'password' => $password,
            'is_operator' => true,
            'email_verified_at' => $user->email_verified_at ?? now(),
        ]);
        Keyring::withoutProtection(fn () => $user->save(), reason: 'app:user');
        if (! $created) {
            $sessions->signOutEverywhere($user);
            // Failed sign-ins before this must not keep the new password out, as after a reset.
            $locks->unlock($user);
            $throttle->clearAccount($user);
        }

        $this->line($created ? "Created {$email}." : "New password for {$email}. Their sessions are signed out.");
        // Raw: the console reads `<…>` and `\<` as markup, and would print another password than it saved.
        $this->output->writeln($password, OutputInterface::OUTPUT_RAW);

        return self::SUCCESS;
    }

    protected function newPassword(): string
    {
        return Str::password(24);
    }
}
