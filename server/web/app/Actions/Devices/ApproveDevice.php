<?php

declare(strict_types=1);

namespace App\Actions\Devices;

use App\Models\Device;
use App\Models\DeviceAuthorization;
use App\Models\Team;
use App\Models\User;
use Illuminate\Support\Facades\DB;
use Illuminate\Validation\ValidationException;

/**
 * Approving a sign-in request: the device record for this user, team and device key comes back
 * (signed out before: restored with its usage) or is created. A new device needs a free place
 * under the limit.
 */
class ApproveDevice
{
    public function handle(DeviceAuthorization $request, User $user, Team $team): Device
    {
        return DB::transaction(function () use ($request, $user, $team): Device {
            $device = Device::withTrashed()
                ->where(['user_id' => $user->id, 'team_id' => $team->id, 'device_key' => $request->device_key])
                ->latest('id')->first();

            $active = $device !== null && ! $device->trashed();
            if (! $active && $user->pairedDevices()->count() >= Device::LIMIT) {
                throw ValidationException::withMessages(['device' => 'You have '.Device::LIMIT.' devices. Sign one out first.']);
            }

            $device ??= new Device(['user_id' => $user->id, 'team_id' => $team->id, 'device_key' => $request->device_key]);
            $device->forceFill(['name' => $request->name, 'platform' => $request->platform, 'deleted_at' => null])->save();
            $request->forceFill(['user_id' => $user->id, 'device_id' => $device->id, 'approved_at' => now()])->save();

            return $device;
        });
    }
}
