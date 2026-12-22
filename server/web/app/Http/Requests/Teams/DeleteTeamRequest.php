<?php

declare(strict_types=1);

namespace App\Http\Requests\Teams;

use App\Models\Team;
use App\Models\User;
use Closure;
use Illuminate\Foundation\Http\FormRequest;
use Illuminate\Support\Facades\Gate;
use Illuminate\Validation\Validator;

/** Deleting the user's current team: the owner types its name to confirm. */
class DeleteTeamRequest extends FormRequest
{
    public function authorize(): bool
    {
        return Gate::allows('delete', $this->team());
    }

    /** @return array<string, array<int, string>> */
    public function rules(): array
    {
        return ['name' => ['required', 'string']];
    }

    /** @return array<int, Closure> */
    public function after(): array
    {
        return [
            function (Validator $validator): void {
                if ($this->input('name') !== $this->team()->name) {
                    $validator->errors()->add('name', 'The team name does not match.');
                }
            },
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
