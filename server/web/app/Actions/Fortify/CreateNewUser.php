<?php

declare(strict_types=1);

namespace App\Actions\Fortify;

use App\Actions\Teams\CreateTeam;
use App\Concerns\PasswordValidationRules;
use App\Concerns\ProfileValidationRules;
use App\Models\TeamInvitation;
use App\Models\User;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Validator;
use Illuminate\Validation\ValidationException;
use Laravel\Fortify\Contracts\CreatesNewUsers;

/**
 * Sign-up: every user gets a personal team. With an invitation code the email must be the invited
 * one; it counts as verified (the link reached it) and the user joins that team and starts in it.
 */
class CreateNewUser implements CreatesNewUsers
{
    use PasswordValidationRules, ProfileValidationRules;

    public function __construct(private readonly CreateTeam $createTeam) {}

    /** @param  array<string, string>  $input */
    public function create(array $input): User
    {
        Validator::make($input, [
            ...$this->profileRules(),
            'password' => $this->passwordRules(),
        ])->validate();

        $invitation = $this->invitation($input);

        return DB::transaction(function () use ($input, $invitation): User {
            $user = User::create([
                'name' => $input['name'],
                'email' => $input['email'],
                'password' => $input['password'],
            ]);
            $this->createTeam->handle($user, $user->name, isPersonal: true);

            if ($invitation instanceof TeamInvitation) {
                $user->forceFill(['email_verified_at' => now()])->save();
                $invitation->team->memberships()->create(['user_id' => $user->id, 'role' => $invitation->role]);
                $invitation->update(['accepted_at' => now()]);
                $user->switchTeam($invitation->team);
            }

            return $user;
        });
    }

    /** @param  array<string, string>  $input */
    private function invitation(array $input): ?TeamInvitation
    {
        $code = $input['invitation'] ?? null;
        if (! is_string($code) || $code === '') {
            return null;
        }
        $invitation = TeamInvitation::where('code', $code)->first();
        if (! $invitation instanceof TeamInvitation || ! $invitation->isPending()
            || strtolower($invitation->email) !== strtolower($input['email'])) {
            throw ValidationException::withMessages(['email' => 'This invitation is no longer valid for this email address.']);
        }

        return $invitation;
    }
}
