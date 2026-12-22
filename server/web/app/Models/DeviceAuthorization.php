<?php

declare(strict_types=1);

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Support\Carbon;

/**
 * A device asking to sign in (device-code flow): the device polls with its device code; a
 * signed-in user approves the short user code in the browser.
 *
 * @property int $id
 * @property string $device_code_hash
 * @property string $user_code
 * @property string $name
 * @property string $platform
 * @property string $device_key
 * @property int|null $user_id
 * @property int|null $device_id
 * @property Carbon|null $approved_at
 * @property Carbon|null $denied_at
 * @property Carbon|null $consumed_at
 * @property Carbon $expires_at
 * @property-read Device|null $device
 */
class DeviceAuthorization extends Model
{
    /** Minutes a sign-in request stays open. */
    public const int MINUTES = 10;

    protected function casts(): array
    {
        return [
            'approved_at' => 'datetime',
            'denied_at' => 'datetime',
            'consumed_at' => 'datetime',
            'expires_at' => 'datetime',
        ];
    }

    /** @return BelongsTo<Device, $this> */
    public function device(): BelongsTo
    {
        return $this->belongsTo(Device::class)->withTrashed();
    }

    public function isOpen(): bool
    {
        return $this->approved_at === null && $this->denied_at === null && $this->expires_at->isFuture();
    }

    /** "ABCD-EFGH" from letters people do not confuse. */
    public static function newUserCode(): string
    {
        $alphabet = 'BCDFGHJKLMNPQRSTVWXZ';
        do {
            $code = '';
            for ($i = 0; $i < 8; $i++) {
                $code .= $alphabet[random_int(0, strlen($alphabet) - 1)];
            }
            $code = substr($code, 0, 4).'-'.substr($code, 4);
        } while (self::where('user_code', $code)->exists());

        return $code;
    }
}
