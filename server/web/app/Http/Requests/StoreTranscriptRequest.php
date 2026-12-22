<?php

declare(strict_types=1);

namespace App\Http\Requests;

use Illuminate\Foundation\Http\FormRequest;

class StoreTranscriptRequest extends FormRequest
{
    public function authorize(): bool
    {
        return true;
    }

    /** @return array<string, list<string>> */
    public function rules(): array
    {
        return [
            'source_id' => ['required', 'string', 'max:128'],
            'text' => ['required', 'string', 'max:1000000'],
            'created_at' => ['required', 'date'],
            'application' => ['nullable', 'string', 'max:255'],
            'application_id' => ['nullable', 'string', 'max:255'],
            'language' => ['nullable', 'string', 'max:32'],
            'audio_seconds' => ['nullable', 'numeric', 'min:0', 'max:86400'],
            'transcription_seconds' => ['nullable', 'numeric', 'min:0', 'max:86400'],
        ];
    }
}
