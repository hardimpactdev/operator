<?php

declare(strict_types=1);

namespace App\Models;

use App\Services\Engine\Engine;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Support\Carbon;
use Illuminate\Support\Str;

/**
 * A signed-in app on a device (docs/platform.md "Device"). Soft-deleted when signed out; its usage
 * stays. The token itself is never stored, only its SHA-256.
 *
 * @property int $id
 * @property int $user_id
 * @property int $team_id
 * @property string $name
 * @property string $platform
 * @property string $device_key
 * @property string|null $token_hash
 * @property int $dictations
 * @property float $audio_seconds
 * @property Carbon|null $last_used_at
 * @property Carbon|null $created_at
 * @property Carbon|null $deleted_at
 * @property-read User $user
 * @property-read Team $team
 */
class Device extends Model
{
    use SoftDeletes;

    /** At most this many signed-in devices per user (all teams). */
    public const int LIMIT = 10;

    /** Unused this long: signed out (devices:prune). */
    public const int IDLE_DAYS = 90;

    public const array PLATFORMS = ['mac', 'ios', 'other'];

    protected function casts(): array
    {
        return [
            'dictations' => 'integer',
            'audio_seconds' => 'float',
            'last_used_at' => 'datetime',
        ];
    }

    /** @return BelongsTo<User, $this> */
    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }

    /** @return BelongsTo<Team, $this> */
    public function team(): BelongsTo
    {
        return $this->belongsTo(Team::class);
    }

    /** A new token for this device (shown once); the old one stops working. */
    public function issueToken(): string
    {
        $token = 'drd_'.Str::random(40);
        $this->forceFill(['token_hash' => hash('sha256', $token), 'last_used_at' => now()])->save();

        return $token;
    }

    public function signOut(): void
    {
        $this->forceFill(['token_hash' => null])->save();
        $this->delete();
        app(Engine::class)->disconnectDevice($this->id);
    }

    public static function findByToken(string $token): ?self
    {
        return $token === '' ? null : self::where('token_hash', hash('sha256', $token))->first();
    }

    /** @param  Builder<self>  $query */
    public function scopeIdle(Builder $query): void
    {
        $since = now()->subDays(self::IDLE_DAYS);
        $query->where(fn (Builder $q) => $q->where('last_used_at', '<', $since)
            ->orWhere(fn (Builder $q) => $q->whereNull('last_used_at')->where('created_at', '<', $since)));
    }

    /** @return array{id: int, name: string, platform: string, team: string, lastUsedAt: ?int, dictations: int, audioSeconds: float, signedOut: bool} */
    public function toSummary(): array
    {
        return [
            'id' => $this->id,
            'name' => $this->name,
            'platform' => $this->platform,
            'team' => $this->team->name,
            'lastUsedAt' => $this->last_used_at?->getTimestamp(),
            'dictations' => $this->dictations,
            'audioSeconds' => $this->audio_seconds,
            'signedOut' => $this->trashed(),
        ];
    }
}
