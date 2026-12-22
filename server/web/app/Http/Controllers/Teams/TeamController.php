<?php

declare(strict_types=1);

namespace App\Http\Controllers\Teams;

use App\Actions\Teams\CreateTeam;
use App\Http\Controllers\Controller;
use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Http\Requests\Teams\SaveTeamRequest;
use App\Models\Team;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;

/** Creating a team and switching between teams (the sidebar's team switcher). */
class TeamController extends Controller
{
    public function store(SaveTeamRequest $request, CreateTeam $createTeam): RedirectResponse
    {
        $team = $createTeam->handle(TeamSettings::user($request), $request->string('name')->toString());

        return to_route('settings.team.edit')->with('toast', ['type' => 'success', 'message' => "{$team->name} is created."]);
    }

    public function switch(Request $request, Team $team): RedirectResponse
    {
        abort_unless(TeamSettings::user($request)->switchTeam($team), 403);

        return back();
    }
}
