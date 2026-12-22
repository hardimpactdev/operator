<?php

declare(strict_types=1);

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use App\Models\Device;
use App\Models\DeviceAuthorization;
use App\Services\Engine\Addresses;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Str;

/**
 * Devices sign in with the device-code flow (RFC 8628's shape): `authorize` gives a device code
 * and a short user code; the app opens `verification_uri_complete` (or shows the code); the device
 * polls `token` until the user approved or denied in the browser. No session, no CSRF.
 */
class DeviceSignInController extends Controller
{
    public function requestCode(Request $request): JsonResponse
    {
        $data = $request->validate([
            'name' => ['required', 'string', 'max:80'],
            'platform' => ['required', 'string', 'in:'.implode(',', Device::PLATFORMS)],
            'device_key' => ['required', 'string', 'min:16', 'max:128'],
        ]);
        $deviceCode = Str::random(48);
        $userCode = DeviceAuthorization::newUserCode();
        (new DeviceAuthorization)->forceFill([
            ...$data,
            'device_code_hash' => hash('sha256', $deviceCode),
            'user_code' => $userCode,
            'expires_at' => now()->addMinutes(DeviceAuthorization::MINUTES),
        ])->save();

        return response()->json([
            'device_code' => $deviceCode,
            'user_code' => $userCode,
            'verification_uri' => url('/device'),
            'verification_uri_complete' => url('/device?code='.$userCode),
            'expires_in' => DeviceAuthorization::MINUTES * 60,
            'interval' => 2,
        ]);
    }

    public function token(Request $request): JsonResponse
    {
        $code = $request->string('device_code')->toString();
        $auth = $code === '' ? null : DeviceAuthorization::with('device')->where('device_code_hash', hash('sha256', $code))->first();

        return match (true) {
            $auth === null, $auth->consumed_at !== null => self::error('invalid_grant'),
            $auth->denied_at !== null => self::error('access_denied'),
            $auth->approved_at === null && $auth->expires_at->isPast() => self::error('expired_token'),
            $auth->approved_at === null => self::error('authorization_pending'),
            default => self::issue($auth, $request),
        };
    }

    public function me(Request $request): JsonResponse
    {
        $device = Device::with('user', 'team')->where('token_hash', hash('sha256', (string) $request->bearerToken()))->first();
        if ($device === null) {
            return self::error('invalid_token', 401);
        }
        $device->forceFill(['last_used_at' => now()])->save();

        return response()->json(['device' => ['id' => $device->id, 'name' => $device->name], 'user' => $device->user->name, 'team' => $device->team->name]);
    }

    public function signOut(Request $request): JsonResponse
    {
        Device::findByToken((string) $request->bearerToken())?->signOut();

        return response()->json(['signed_out' => true]);
    }

    private static function issue(DeviceAuthorization $auth, Request $request): JsonResponse
    {
        $device = $auth->device;
        if ($device === null || $device->trashed()) {
            return self::error('access_denied');
        }
        $token = $device->issueToken();
        $auth->forceFill(['consumed_at' => now()])->save();
        $device->load('team', 'user');

        return response()->json([
            'token' => $token,
            'device' => ['id' => $device->id, 'name' => $device->name],
            'user' => $device->user->name,
            'team' => $device->team->name,
            // Where the device dictates (the engine's WebSocket), as the overview shows it.
            'addresses' => array_filter([Addresses::for($request)['operator']]),
            // Where the iPhone dictates (the OpenAI-compatible API); the web host may not carry it.
            'openai' => Addresses::for($request)['openai'],
        ]);
    }

    private static function error(string $code, int $status = 400): JsonResponse
    {
        return response()->json(['error' => $code], $status);
    }
}
