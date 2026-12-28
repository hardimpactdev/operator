<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Actions\Devices\ApproveDevice;
use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Models\Device;
use App\Models\DeviceAuthorization;
use App\Models\Team;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Inertia\Inertia;
use Inertia\Response;
use Symfony\Component\HttpFoundation\Response as HttpResponse;

/** /device: a signed-in user approves (for one of their teams) or denies a device's sign-in. */
class DeviceApprovalController extends Controller
{
    public function show(Request $request): Response
    {
        $user = TeamSettings::user($request);
        $code = strtoupper(trim($request->string('code')->toString()));
        $auth = $code === '' ? null : DeviceAuthorization::where('user_code', $code)->first();

        return Inertia::render('device/approve', [
            'code' => $code,
            'request' => $auth === null ? null : [
                'code' => $auth->user_code,
                'name' => $auth->name,
                'platform' => $auth->platform,
                'open' => $auth->isOpen(),
                'approved' => $auth->approved_at !== null,
            ],
            'teams' => $user->teams()->orderBy('name')->get()->map(fn (Team $t): array => ['id' => $t->id, 'name' => $t->name, 'isPersonal' => $t->is_personal])->values(),
            'currentTeamId' => $user->current_team_id,
            'devices' => $user->pairedDevices()->with('team')->orderByDesc('last_used_at')->get()->map(fn (Device $d): array => $d->toSummary())->values(),
            'limit' => Device::LIMIT,
        ]);
    }

    public function approve(Request $request, string $code, ApproveDevice $approve): RedirectResponse|HttpResponse
    {
        $user = TeamSettings::user($request);
        $auth = DeviceAuthorization::where('user_code', $code)->firstOrFail();
        abort_unless($auth->isOpen(), 410, 'This sign-in request is no longer open.');
        $team = $user->teams()->whereKey($request->integer('team_id'))->first();
        abort_unless($team instanceof Team, 403);
        $device = $approve->handle($auth, $user, $team);

        // The iPhone presents this page in a sign-in sheet. Sending the browser to the app's
        // URL closes the sheet; the app is already polling and stores the token from /api/devices/token.
        if ($auth->platform === 'ios') {
            return Inertia::location('operator://signin');
        }

        return back()->with('toast', ['type' => 'success', 'message' => "{$device->name} is signed in to {$team->name}."]);
    }

    public function deny(string $code): RedirectResponse
    {
        $auth = DeviceAuthorization::where('user_code', $code)->firstOrFail();
        abort_unless($auth->isOpen(), 410, 'This sign-in request is no longer open.');
        $auth->forceFill(['denied_at' => now()])->save();

        return back()->with('toast', ['type' => 'success', 'message' => 'Sign-in denied.']);
    }
}
