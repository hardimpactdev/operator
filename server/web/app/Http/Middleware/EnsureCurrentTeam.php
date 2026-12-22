<?php

declare(strict_types=1);

namespace App\Http\Middleware;

use App\Actions\Teams\CreateTeam;
use App\Models\User;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

/** Every signed-in user works in a team: their current one, else another, else a new personal team. */
class EnsureCurrentTeam
{
    public function __construct(private readonly CreateTeam $createTeam) {}

    public function handle(Request $request, Closure $next): Response
    {
        $user = $request->user();
        if ($user instanceof User && ($user->current_team_id === null || ! $user->currentTeam || ! $user->belongsToTeam($user->currentTeam))) {
            $team = $user->fallbackTeam();
            $team === null ? $this->createTeam->handle($user, $user->name, isPersonal: true) : $user->switchTeam($team);
        }

        return $next($request);
    }
}
