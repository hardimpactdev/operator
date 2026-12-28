<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Http\Controllers\Settings\TeamController;
use App\Models\Device;
use App\Models\DevicePairing;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Inertia\Inertia;
use Symfony\Component\HttpFoundation\Response;

/** Devices: where you are signed in and how much each device dictated, signed-out ones too. */
class DevicesController extends Controller
{
    public function index(Request $request): Response
    {
        $user = TeamController::user($request);
        $devices = $user->pairedDevices()->withTrashed()->with('team')
            ->orderByRaw('deleted_at is not null')->orderByDesc('audio_seconds')->get();
        $mostUsed = $devices->sortByDesc('audio_seconds')->first();

        $pairing = $request->query('pairing');
        $response = Inertia::render('devices/Index', [
            'pairing' => $pairing !== null
                ? app(DevicePairingController::class)->details($request, DevicePairing::findOrFail($request->integer('pairing')))
                : null,
            'devices' => $devices->map(fn (Device $d): array => $d->toSummary())->values(),
            'stats' => [
                'signedIn' => $devices->reject(fn (Device $d): bool => $d->trashed())->count(),
                'limit' => Device::LIMIT,
                'audioSeconds' => round($devices->sum(fn (Device $d): float => $d->audio_seconds), 1),
                'dictations' => $devices->sum(fn (Device $d): int => $d->dictations),
                'mostUsed' => $mostUsed !== null && $mostUsed->audio_seconds > 0
                    ? ['name' => $mostUsed->name, 'audioSeconds' => $mostUsed->audio_seconds]
                    : null,
            ],
            'idleDays' => Device::IDLE_DAYS,
            'now' => time(),
        ])->toResponse($request);
        $response->headers->set('Cache-Control', 'no-store');
        $response->headers->set('Referrer-Policy', 'no-referrer');

        return $response;
    }

    public function destroy(Request $request, Device $device): RedirectResponse
    {
        abort_unless($device->user_id === TeamController::user($request)->id, 404);
        $device->signOut();

        return back()->with('toast', ['type' => 'success', 'message' => "{$device->name} is signed out."]);
    }
}
