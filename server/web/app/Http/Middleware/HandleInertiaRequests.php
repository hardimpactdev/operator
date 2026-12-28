<?php

declare(strict_types=1);

namespace App\Http\Middleware;

use App\Models\User;
use Illuminate\Http\Request;
use Inertia\Middleware;
use Keyring\Facades\Keyring;

class HandleInertiaRequests extends Middleware
{
    /**
     * The root template that's loaded on the first page visit.
     *
     * @see https://inertiajs.com/server-side-setup#root-template
     *
     * @var string
     */
    protected $rootView = 'app';

    /**
     * Determines the current asset version.
     *
     * @see https://inertiajs.com/asset-versioning
     */
    public function version(Request $request): ?string
    {
        return parent::version($request);
    }

    /**
     * Define the props that are shared by default.
     *
     * @see https://inertiajs.com/shared-data
     *
     * @return array<string, mixed>
     */
    public function share(Request $request): array
    {
        $data = [
            ...parent::share($request),
            'app' => [
                'name' => config('app.name'),
                'timezone' => config('app.timezone'),
                'locale' => config('app.locale'),
            ],
            'location' => [
                'current' => $request->url(),
                'previous' => $request->headers->get('referer'),
            ],
            'auth' => [
                'user' => $request->user(),
            ],
            // The team the user works in and the teams they can switch to (sidebar).
            'currentTeam' => fn (): ?array => self::currentTeam($request),
            'teams' => fn (): array => $request->user() instanceof User ? $request->user()->toUserTeams(includeCurrent: true)->all() : [],
            // A new or rotated client token, shown once (ClientsController), and toasts.
            'flash' => [
                'newToken' => fn () => $request->session()->get('newToken'),
                'toast' => fn () => $request->session()->get('toast'),
                // The team a new account from an invitation starts in (CreateNewUser).
                'joiningTeam' => fn () => $request->session()->get('joiningTeam'),
            ],
            // What Keyring just did, such as a confirmed email address.
            'statusMessage' => fn (): ?string => Keyring::statusMessage($request->session()->get('status')),
            'sidebarOpen' => ! $request->hasCookie('sidebar_state') || $request->cookie('sidebar_state') === 'true',
        ];

        return $data;
    }

    /** @return array{id: int, name: string, isPersonal: bool, members: int, role: ?string}|null */
    private static function currentTeam(Request $request): ?array
    {
        $user = $request->user();
        if (! $user instanceof User) {
            return null;
        }
        $team = $user->currentTeam;
        if ($team === null) {
            return null;
        }

        return [
            'id' => $team->id,
            'name' => $team->name,
            'isPersonal' => $team->is_personal,
            'members' => $team->memberships()->count(),
            'role' => $user->teamRole($team)?->label(),
        ];
    }
}
