<?php

declare(strict_types=1);

namespace App\Http\Requests\Teams;

use App\Enums\TeamRole;
use App\Models\Team;
use App\Models\User;
use App\Rules\UniqueTeamInvitation;
use Illuminate\Foundation\Http\FormRequest;
use Illuminate\Validation\Rule;

/** An invitation to the user's current team. */
class CreateTeamInvitationRequest extends FormRequest
{
    /** @return array<string, array<int, mixed>> */
    public function rules(): array
    {
        return [
            'email' => ['required', 'string', 'email', 'max:255', new UniqueTeamInvitation($this->team())],
            'role' => ['required', 'string', Rule::in(array_column(TeamRole::assignable(), 'value'))],
        ];
    }

    public function team(): Team
    {
        $user = $this->user();
        $team = $user instanceof User ? $user->currentTeam : null;
        abort_unless($team instanceof Team, 404);

        return $team;
    }
}
