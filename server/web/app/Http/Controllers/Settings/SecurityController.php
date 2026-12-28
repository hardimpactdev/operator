<?php

declare(strict_types=1);

namespace App\Http\Controllers\Settings;

use App\Http\Controllers\Controller;
use App\Models\User;
use Illuminate\Http\Request;
use Inertia\Inertia;
use Inertia\Response;
use Keyring\Changes\AuthenticatorChanges;
use Keyring\Facades\Keyring;
use Keyring\Factors\Totp;
use Keyring\Models\Authenticator;
use Keyring\Support\PasswordRules;

class SecurityController extends Controller
{
    /**
     * Show the user's security settings page. Keyring's routes make the
     * changes, so this only says what the page needs to show.
     */
    public function edit(Request $request, AuthenticatorChanges $changes, Totp $totp): Response
    {
        /** @var User $user */
        $user = $request->user();
        $keyring = $user->keyring;

        return Inertia::render('settings/security', [
            'authenticators' => $keyring->all()
                ->reject(fn (Authenticator $authenticator): bool => $authenticator->isVirtual())
                ->map(fn (Authenticator $authenticator): array => [
                    ...$authenticator->factor()->present($authenticator),
                    'addedAgo' => $authenticator->created_at?->diffForHumans(),
                    'lastUsedAgo' => $authenticator->last_used_at?->diffForHumans(),
                ])
                ->values()
                ->all(),
            'hasPassword' => Keyring::hasPassword($user),
            'asksCurrentPassword' => $keyring->takesCurrentPassword(),
            'asksPasswordToAdd' => $changes->needsPassword($user, $totp),
            'minimumPasswordLength' => PasswordRules::min($keyring->counted()->hasSecondFactor()),
        ]);
    }
}
