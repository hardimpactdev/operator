<?php

declare(strict_types=1);

namespace App\Console\Commands;

use App\Models\User;
use Illuminate\Console\Attributes\Description;
use Illuminate\Console\Attributes\Signature;
use Illuminate\Console\Command;
use Illuminate\Support\Str;

/**
 * The platform's operator: creates the user (or gives an existing one a new password) and makes
 * them an operator, who sees the engine, its GPUs and its clients. The email counts as verified;
 * the first request gives a new user a personal team. Prints the password once.
 */
#[Signature('app:user {email : The login email} {--name=Admin : The display name}')]
#[Description('Create an operator, or reset their password, and print the password')]
class AdminUser extends Command
{
    public function handle(): int
    {
        $email = (string) $this->argument('email');
        if (filter_var($email, FILTER_VALIDATE_EMAIL) === false) {
            $this->error("Not an email address: {$email}");

            return self::FAILURE;
        }

        $password = Str::password(24);
        $user = User::query()->firstOrNew(['email' => $email]);
        $created = ! $user->exists;
        if ($created) {
            $user->name = (string) $this->option('name');
        }
        $user->password = $password;
        $user->is_operator = true;
        $user->save();
        if (! $user->hasVerifiedEmail()) {
            $user->markEmailAsVerified();
        }

        $this->line($created ? "Created {$email}." : "New password for {$email}.");
        $this->line($password);

        return self::SUCCESS;
    }
}
