<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Http\Controllers\Settings\TeamController;
use App\Models\Device;
use App\Services\Engine\Addresses;
use App\Services\Engine\Engine;
use App\Services\Engine\EngineRequestFailed;
use App\Services\Engine\EngineUnavailable;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Inertia\Response;
use Inertia\ResponseFactory;

class ServerController extends Controller
{
    /** The engine (operators), with the user's signed-in devices. */
    public function show(Request $request, Engine $engine): ResponseFactory|Response
    {
        try {
            $status = $engine->status();
            $error = null;
        } catch (EngineUnavailable $e) {
            [$status, $error] = [null, $e->getMessage()];
        }

        return inertia('server/Show', [
            'status' => $status,
            'devices' => TeamController::user($request)->pairedDevices()->with('team')
                ->orderByDesc('last_used_at')->get()
                ->map(fn (Device $device): array => $device->toSummary())->values(),
            'addresses' => Addresses::for(request()),
            'engineError' => $error,
            'now' => time(),
        ]);
    }

    /** Model precision (operators): Auto, 16-bit or 8-bit Dictionary model; the engine restarts when it changes. */
    public function updatePrecision(Request $request, Engine $engine): RedirectResponse
    {
        $weights = $request->validate(['weights' => ['required', 'in:auto,bf16,int8']])['weights'];

        try {
            $answer = $engine->updateSettings(is_string($weights) ? $weights : 'auto');
        } catch (EngineUnavailable|EngineRequestFailed $e) {
            return back()->withErrors(['weights' => $e->getMessage()]);
        }

        return back()->with('toast', ['type' => 'success', 'message' => ($answer['restart'] ?? false) === true
            ? 'Saved. The server restarts to load the models; devices use their local models for about a minute.'
            : 'Saved. The server already runs this way.']);
    }
}
