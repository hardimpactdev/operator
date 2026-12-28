<?php

declare(strict_types=1);

namespace App\Http\Controllers\Settings;

use App\Http\Controllers\Controller;
use App\Http\Requests\Settings\ProfileUpdateRequest;
use App\Models\User;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Inertia\Inertia;
use Inertia\Response;
use Keyring\Changes\EmailChanges;
use Keyring\Login\SignIn;

class ProfileController extends Controller
{
    /**
     * Show the user's profile settings page.
     */
    public function edit(Request $request, EmailChanges $emailChanges): Response
    {
        /** @var User $user */
        $user = $request->user();
        $pending = $emailChanges->pending($user);

        return Inertia::render('settings/profile', [
            'pendingEmail' => $pending === null ? null : [
                'email' => $pending->value,
                'confirmed' => $pending->confirmed_at !== null,
                'needsCurrentConfirmation' => $pending->needsCurrentConfirmation(),
            ],
            'status' => $request->session()->get('status'),
        ]);
    }

    /**
     * Update the user's name. The email address only changes through
     * Keyring's own routes, once the new address has confirmed.
     */
    public function update(ProfileUpdateRequest $request): RedirectResponse
    {
        $request->user()?->update($request->safe()->only('name'));

        return to_route('settings.profile.edit');
    }

    /**
     * Delete the user's account. The route's keyring.fresh middleware has
     * confirmed that it's them, with or without a password.
     */
    public function destroy(Request $request, SignIn $signIn): JsonResponse|RedirectResponse
    {
        // Signing out first keeps the guard from saving the deleted user again.
        $signIn->out($request)?->delete();

        return $request->expectsJson()
            ? response()->json(['redirect' => url('/')])
            : redirect('/');
    }
}
