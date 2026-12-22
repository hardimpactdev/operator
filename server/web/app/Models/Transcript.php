<?php

declare(strict_types=1);

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Support\Carbon;

/**
 * @property int $id
 * @property int $user_id
 * @property int $device_id
 * @property string $text
 * @property string $preview
 * @property string $device_name
 * @property string $platform
 * @property string|null $application
 * @property string|null $application_id
 * @property string|null $language
 * @property float|null $audio_seconds
 * @property float|null $transcription_seconds
 * @property int $word_count
 * @property Carbon $recorded_at
 */
class Transcript extends Model
{
    /** @var list<string> */
    protected $fillable = ['user_id', 'device_id', 'source_id', 'text', 'preview', 'device_name', 'platform',
        'application', 'application_id', 'language', 'audio_seconds', 'transcription_seconds', 'word_count', 'recorded_at'];

    protected function casts(): array
    {
        return ['recorded_at' => 'datetime', 'audio_seconds' => 'float', 'transcription_seconds' => 'float', 'word_count' => 'integer'];
    }

    /** @return BelongsTo<User, $this> */
    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }

    /** @return BelongsTo<Device, $this> */
    public function device(): BelongsTo
    {
        return $this->belongsTo(Device::class)->withTrashed();
    }

    /** @return array<string, int|float|string|null> */
    public function summary(): array
    {
        return [
            'id' => $this->id, 'preview' => $this->preview,
            'device' => $this->device_name, 'platform' => $this->platform,
            'application' => $this->application, 'language' => $this->language,
            'audioSeconds' => $this->audio_seconds, 'transcriptionSeconds' => $this->transcription_seconds,
            'words' => $this->word_count, 'createdAt' => $this->recorded_at->toISOString(),
        ];
    }
}
