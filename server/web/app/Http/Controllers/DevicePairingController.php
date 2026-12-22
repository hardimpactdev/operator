<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Actions\Devices\ApproveDevice;
use App\Http\Controllers\Settings\TeamController;
use App\Models\DeviceAuthorization;
use App\Models\DevicePairing;
use App\Models\User;
use App\Services\Engine\Addresses;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Str;
use Inertia\Inertia;
use Symfony\Component\HttpFoundation\Response;

class DevicePairingController extends Controller
{
    public function store(Request $request): RedirectResponse
    {
        $data = $request->validate(['name' => ['required', 'string', 'max:80']]);
        $user = TeamController::user($request);
        $team = TeamController::team($user);
        $code = Str::random(48);
        $pairing = new DevicePairing;
        $pairing->forceFill([
            'user_id' => $user->id, 'team_id' => $team->id, 'name' => $data['name'],
            'code' => $code, 'code_hash' => hash('sha256', $code),
            'expires_at' => now()->addMinutes(DevicePairing::MINUTES),
        ])->save();

        return to_route('devices.index', ['pairing' => $pairing->id]);
    }

    public function show(Request $request, DevicePairing $pairing): RedirectResponse
    {
        $this->details($request, $pairing);

        return to_route('devices.index', ['pairing' => $pairing->id]);
    }

    /** @return array{team: string, name: string|null, pairingUrl: string|null, expiresAt: int, connected: bool} */
    public function details(Request $request, DevicePairing $pairing): array
    {
        $user = TeamController::user($request);
        abort_unless($pairing->user_id === $user->id, 404);
        $team = $user->teams()->findOrFail($pairing->team_id);
        $code = $pairing->code;
        $active = $code !== null && $pairing->consumed_at === null && $pairing->expires_at->isFuture();

        return [
            'name' => $pairing->name,
            'team' => $team->name,
            'pairingUrl' => $active ? url('/pair').'#code='.rawurlencode($code) : null,
            'expiresAt' => $pairing->expires_at->getTimestamp(),
            'connected' => $pairing->device_id !== null,
        ];
    }

    public function landing(Request $request): Response
    {
        $response = Inertia::render('device/pair', ['platform' => $request->getSchemeAndHttpHost()])
            ->toResponse($request);
        $response->headers->set('Cache-Control', 'no-store');
        $response->headers->set('Referrer-Policy', 'no-referrer');

        return $response;
    }

    public function redeem(Request $request, ApproveDevice $approve): JsonResponse
    {
        $data = $request->validate([
            'code' => ['required', 'string', 'size:48'],
            'name' => ['required', 'string', 'max:80'],
            'platform' => ['required', 'in:ios'],
            'device_key' => ['required', 'string', 'min:16', 'max:128'],
        ]);

        return DB::transaction(function () use ($data, $request, $approve): JsonResponse {
            $pairing = DevicePairing::where('code_hash', hash('sha256', $data['code']))->lockForUpdate()->first();
            if ($pairing === null || DevicePairing::whereKey($pairing->id)->whereNull('consumed_at')
                ->where('expires_at', '>', now())->update(['consumed_at' => now(), 'code' => null]) !== 1) {
                return response()->json(['error' => 'invalid_pairing', 'message' => 'This QR code expired or was already used. Generate a new one.'], 400);
            }
            $user = User::lockForUpdate()->findOrFail($pairing->user_id);
            $team = $user->teams()->findOrFail($pairing->team_id);
            // Reuse device restoration and the account-wide device limit.
            $auth = new DeviceAuthorization;
            $auth->forceFill([
                'name' => $pairing->name ?? $data['name'], 'platform' => $data['platform'], 'device_key' => $data['device_key'],
                'device_code_hash' => hash('sha256', Str::random(48)),
                'user_code' => DeviceAuthorization::newUserCode(),
                'expires_at' => $pairing->expires_at, 'consumed_at' => now(),
            ]);
            $device = $approve->handle($auth, $user, $team);
            $token = $device->issueToken();
            $pairing->forceFill(['consumed_at' => now(), 'code' => null, 'device_id' => $device->id])->save();

            return response()->json([
                'token' => $token, 'device' => ['id' => $device->id, 'name' => $device->name],
                'user' => $user->name, 'team' => $team->name,
                'addresses' => array_filter([Addresses::for($request)['openai']]),
            ])->header('Cache-Control', 'no-store');
        });
    }
}
