<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Services\Engine\Engine;
use App\Services\Engine\EngineRequestFailed;
use App\Services\Engine\EngineUnavailable;
use Closure;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Validation\Rule;

/**
 * The server's clients (server/README.md "Clients"). Every change goes to the engine's admin API;
 * a new or rotated token comes back once, as the `newToken` flash.
 */
class ClientsController extends Controller
{
    public function store(Request $request, Engine $engine): RedirectResponse
    {
        $data = $this->validated($request);

        return $this->engine(function () use ($engine, $data): RedirectResponse {
            $made = $engine->createClient($data['name'], $data['kind']);

            return back()->with('newToken', ['token' => $made['token'], 'client' => $made['client'], 'rotated' => false]);
        });
    }

    public function update(Request $request, Engine $engine, string $id): RedirectResponse
    {
        $data = $this->validated($request);

        return $this->engine(function () use ($engine, $id, $data): RedirectResponse {
            $engine->updateClient($id, $data['name'], $data['kind']);

            return back()->with('toast', ['type' => 'success', 'message' => "Saved {$data['name']}."]);
        });
    }

    public function rotate(Engine $engine, string $id): RedirectResponse
    {
        return $this->engine(function () use ($engine, $id): RedirectResponse {
            $made = $engine->rotateClient($id);

            return back()->with('newToken', ['token' => $made['token'], 'client' => $made['client'], 'rotated' => true]);
        });
    }

    public function revoke(Engine $engine, string $id): RedirectResponse
    {
        return $this->engine(function () use ($engine, $id): RedirectResponse {
            $engine->revokeClient($id);

            return back()->with('toast', ['type' => 'success', 'message' => 'Revoked. Its open connections are closed.']);
        });
    }

    public function destroy(Engine $engine, string $id): RedirectResponse
    {
        return $this->engine(function () use ($engine, $id): RedirectResponse {
            $engine->deleteClient($id);

            return back()->with('toast', ['type' => 'success', 'message' => 'Deleted.']);
        });
    }

    /** @return array{name: string, kind: string} */
    private function validated(Request $request): array
    {
        /** @var array{name: string, kind: string} */
        return $request->validate([
            'name' => ['required', 'string', 'max:80'],
            'kind' => ['required', Rule::in(Engine::KINDS)],
        ]);
    }

    /** @param Closure(): RedirectResponse $action */
    private function engine(Closure $action): RedirectResponse
    {
        try {
            return $action();
        } catch (EngineUnavailable|EngineRequestFailed $e) {
            return back()->withErrors(['engine' => $e->getMessage()]);
        }
    }
}
