<?php

declare(strict_types=1);

namespace App\Actions\Keyring;

use App\Actions\Teams\CreateTeam;
use App\Models\TeamInvitation;
use App\Models\User;
use Illuminate\Support\Arr;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Validator;
use Illuminate\Validation\ValidationException;
use Keyring\Contracts\CreatesNewUsers;
use Keyring\Facades\Keyring;

/**
 * Sign-up: every user gets a personal team. With an invitation code the email must be the invited
 * one. Only the proof from the invitation's email shows that the user reads that mailbox: with it the
 * address counts as verified and the user joins that team and starts in it. The team can see the code
 * too, so without the proof the account verifies its address first and accepts the invitation then.
 */
class CreateNewUser implements CreatesNewUsers
{
    use PasswordValidationRules;

    public function __construct(private readonly CreateTeam $createTeam) {}

    /**
     * Validate a registration. Whether the address is taken is not checked here: Keyring does that
     * once this has passed, and answers the same way either way.
     *
     * @param  array<string, mixed>  $input
     * @return array<string, mixed>
     */
    public function validate(array $input): array
    {
        $input['email'] = is_string($input['email'] ?? null) ? Keyring::normalizeUsername($input['email']) : null;

        $validated = Validator::make($input, [
            'name' => ['required', 'string', 'max:255'],
            'email' => ['required', 'string', 'email', 'max:255'],
            'password' => $this->passwordRules(context: [$input['name'] ?? null, $input['email']]),
            'invitation' => ['nullable', 'string'],
            'invitation_proof' => ['nullable', 'string'],
        ])->validate();

        $invitation = $this->invitation($validated);
        if ($invitation?->isProvenBy($validated['invitation_proof'] ?? null) && request()->hasSession()) {
            // The login page's message: this account needs no verification email.
            session()->flash('joiningTeam', $invitation->team->name);
        }

        return $validated;
    }

    /**
     * Create the user from what validate() returned. Keyring only calls this for an address nobody
     * has, inside a transaction.
     *
     * @param  array<string, mixed>  $input
     */
    public function create(array $input): User
    {
        // Read again under a lock, so a link sent twice at once is only used once.
        $invitation = $this->invitation($input, lock: true);

        $user = User::create([
            'name' => $input['name'],
            'email' => $input['email'],
            'password' => Hash::make(Arr::string($input, 'password')),
        ]);
        $this->createTeam->handle($user, $user->name, isPersonal: true);

        if ($invitation?->isProvenBy($input['invitation_proof'] ?? null)) {
            $user->forceFill(['email_verified_at' => now()])->save();
            $invitation->team->memberships()->create(['user_id' => $user->id, 'role' => $invitation->role]);
            $invitation->update(['accepted_at' => now()]);
            $user->switchTeam($invitation->team);
        }

        return $user;
    }

    /** @param  array<string, mixed>  $input */
    private function invitation(array $input, bool $lock = false): ?TeamInvitation
    {
        $code = $input['invitation'] ?? null;
        if (! is_string($code) || $code === '') {
            return null;
        }
        $invitation = TeamInvitation::with('team')->where('code', $code)->when($lock, fn ($query) => $query->lockForUpdate())->first();
        if (! $invitation instanceof TeamInvitation || ! $invitation->isPending()
            || Keyring::normalizeUsername($invitation->email) !== $input['email']) {
            throw ValidationException::withMessages(['email' => 'This invitation is no longer valid for this email address.']);
        }

        return $invitation;
    }
}
