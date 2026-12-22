<?php

declare(strict_types=1);

namespace App\Http\Controllers\Api;

use App\Actions\StoreTranscript;
use App\Http\Controllers\Controller;
use App\Http\Requests\StoreTranscriptRequest;
use App\Models\Device;
use Illuminate\Http\JsonResponse;

class DeviceTranscriptController extends Controller
{
    public function store(StoreTranscriptRequest $request, StoreTranscript $store): JsonResponse
    {
        $device = Device::findByToken($request->bearerToken() ?? '');
        abort_if($device === null, 401);
        $transcript = $store->handle($device, $request->validated());

        return response()->json(['id' => $transcript->id]);
    }
}
