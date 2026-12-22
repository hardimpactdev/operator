<?php

declare(strict_types=1);

namespace App\Http\Controllers\Internal;

use App\Actions\StoreTranscript;
use App\Http\Controllers\Controller;
use App\Http\Requests\StoreTranscriptRequest;
use App\Models\Device;
use Illuminate\Http\JsonResponse;

class EngineTranscriptController extends Controller
{
    public function store(StoreTranscriptRequest $request, StoreTranscript $store): JsonResponse
    {
        $deviceId = $request->validate(['device_id' => ['required', 'integer']])['device_id'];
        $device = Device::withTrashed()->where('id', $deviceId)->firstOrFail();
        $transcript = $store->handle($device, $request->validated());

        return response()->json(['id' => $transcript->id]);
    }
}
