<?php

declare(strict_types=1);

namespace App\Http\Controllers\Internal;

use App\Http\Controllers\Controller;
use App\Models\Device;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;

/**
 * The engine's view of devices: who a device token belongs to (the engine caches it briefly) and
 * the usage it measured. Called by the engine with its admin token, never by browsers.
 */
class EngineDevicesController extends Controller
{
    public function authenticate(Request $request): JsonResponse
    {
        $device = Device::findByToken($request->string('token')->toString());
        if ($device === null) {
            return response()->json(['error' => 'unknown_token'], 404);
        }
        $device->load('user', 'team');
        $device->forceFill(['last_used_at' => now()])->save();

        return response()->json([
            'device_id' => $device->id,
            'name' => $device->name,
            'user_id' => $device->user_id,
            'user' => $device->user->name,
            'team_id' => $device->team_id,
            'team' => $device->team->name,
        ]);
    }

    public function usage(Request $request): JsonResponse
    {
        $items = $request->validate([
            'items' => ['required', 'array', 'max:1000'],
            'items.*.device_id' => ['required', 'integer'],
            'items.*.dictations' => ['required', 'integer', 'min:0'],
            'items.*.audio_seconds' => ['required', 'numeric', 'min:0'],
        ])['items'];

        DB::transaction(function () use ($items): void {
            foreach ($items as $item) {
                Device::withTrashed()->whereKey(intval($item['device_id']))->incrementEach(
                    ['dictations' => intval($item['dictations']), 'audio_seconds' => floatval($item['audio_seconds'])],
                    ['last_used_at' => now()],
                );
            }
        });

        return response()->json(['ok' => true]);
    }
}
