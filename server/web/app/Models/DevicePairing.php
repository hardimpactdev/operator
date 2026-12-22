<?php

declare(strict_types=1);

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Support\Carbon;

/**
 * A server-initiated, single-use invitation to sign in a device.
 *
 * @property int $id
 * @property int $user_id
 * @property int $team_id
 * @property int|null $device_id
 * @property string|null $name
 * @property string|null $code
 * @property Carbon $expires_at
 * @property Carbon|null $consumed_at
 */
class DevicePairing extends Model
{
    public const int MINUTES = 10;

    protected function casts(): array
    {
        return ['code' => 'encrypted', 'expires_at' => 'datetime', 'consumed_at' => 'datetime'];
    }
}
