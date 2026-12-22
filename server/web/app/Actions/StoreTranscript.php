<?php

declare(strict_types=1);

namespace App\Actions;

use App\Models\Device;
use App\Models\Transcript;
use Illuminate\Support\Str;

class StoreTranscript
{
    /** @param array<string, mixed> $data */
    public function handle(Device $device, array $data): Transcript
    {
        $text = $data['text'];
        if (! is_string($text)) {
            throw new \InvalidArgumentException('Transcript text must be a string.');
        }
        $words = preg_split('/\s+/u', trim($text), -1, PREG_SPLIT_NO_EMPTY) ?: [];

        return Transcript::updateOrCreate(
            ['device_id' => $device->id, 'source_id' => $data['source_id']],
            [
                'user_id' => $device->user_id, 'text' => $text,
                'preview' => Str::limit(preg_replace('/\s+/u', ' ', $text) ?? $text, 160),
                'device_name' => $device->name, 'platform' => $device->platform,
                'recorded_at' => $data['created_at'], 'word_count' => count($words),
                'application' => $data['application'] ?? null,
                'application_id' => $data['application_id'] ?? null,
                'language' => $data['language'] ?? null,
                'audio_seconds' => $data['audio_seconds'] ?? null,
                'transcription_seconds' => $data['transcription_seconds'] ?? null,
            ],
        );
    }
}
