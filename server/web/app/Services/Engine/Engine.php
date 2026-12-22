<?php

declare(strict_types=1);

namespace App\Services\Engine;

use Illuminate\Http\Client\ConnectionException;
use Illuminate\Http\Client\PendingRequest;
use Illuminate\Http\Client\Response;
use Illuminate\Support\Facades\Http;

/**
 * The engine's admin API (server/engine/operator_server/admin_api.py). Clients and status live in
 * the engine; this app only shows and changes them.
 *
 * @phpstan-type Usage array{connections: int, requests: int, audio_seconds: float, last_address: ?string, days: array<string, array{requests: int, audio_seconds: float}>}
 * @phpstan-type Client array{id: string, name: string, kind: string, token_hint: string, created_at: float, last_seen_at: ?float, revoked_at: ?float, environment: bool, usage: Usage, live_connections: int}
 */
class Engine
{
    /** @var list<string> */
    public const array KINDS = ['operator', 'diction', 'gateway', 'other'];

    /** @return array<string, mixed> */
    public function status(): array
    {
        return $this->json(fn (): Response => $this->request()->get('/admin/status'));
    }

    /** @return list<Client> */
    public function clients(): array
    {
        /** @var list<Client> */
        return $this->json(fn (): Response => $this->request()->get('/admin/clients'))['clients'] ?? [];
    }

    /** @return array{client: Client, token: string} */
    public function createClient(string $name, string $kind): array
    {
        /** @var array{client: Client, token: string} */
        return $this->json(fn (): Response => $this->request()->post('/admin/clients', ['name' => $name, 'kind' => $kind]));
    }

    /** @return array{client: Client} */
    public function updateClient(string $id, string $name, string $kind): array
    {
        /** @var array{client: Client} */
        return $this->json(fn (): Response => $this->request()->patch("/admin/clients/{$id}", ['name' => $name, 'kind' => $kind]));
    }

    /** @return array{client: Client, token: string} */
    public function rotateClient(string $id): array
    {
        /** @var array{client: Client, token: string} */
        return $this->json(fn (): Response => $this->request()->post("/admin/clients/{$id}/rotate"));
    }

    public function revokeClient(string $id): void
    {
        $this->json(fn (): Response => $this->request()->post("/admin/clients/{$id}/revoke"));
    }

    public function deleteClient(string $id): void
    {
        $this->json(fn (): Response => $this->request()->delete("/admin/clients/{$id}"));
    }

    private function request(): PendingRequest
    {
        return Http::baseUrl($this->adminUrl())
            ->withToken($this->adminToken())
            ->acceptJson()
            ->timeout(config()->float('operator.engine.timeout'))
            ->throwIf(false);
    }

    /** Asks the engine to drop a signed-out device at once (cache and open connections). Best effort. */
    public function disconnectDevice(int $deviceId): void
    {
        try {
            $this->request()->timeout(1)->post("/admin/devices/{$deviceId}/disconnect");
        } catch (\Throwable) {
            // The engine re-checks tokens within a minute anyway.
        }
    }

    private function adminUrl(): string
    {
        return config()->string('operator.engine.admin_url');
    }

    /** The engine's admin token; the engine also uses it to call the platform (/internal). */
    /**
     * Saves the model precision (auto, bf16 or int8); the engine restarts when what it loads changes.
     *
     * @return array<string, mixed>
     */
    public function updateSettings(string $weights): array
    {
        return $this->json(fn (): Response => $this->request()->put('/admin/settings', ['weights' => $weights]));
    }

    public function adminToken(): string
    {
        $token = config('operator.engine.admin_token');
        if (is_string($token) && $token !== '') {
            return $token;
        }
        $file = config('operator.engine.admin_token_file');
        if (is_string($file) && $file !== '' && is_readable($file)) {
            return trim((string) file_get_contents($file));
        }

        return '';
    }

    /**
     * The answer of one admin API call, decoded.
     *
     * @param  \Closure(): Response  $call
     * @return array<string, mixed>
     */
    private function json(\Closure $call): array
    {
        try {
            $response = $call();
        } catch (ConnectionException $e) {
            throw new EngineUnavailable('The engine does not answer at '.$this->adminUrl().'.', previous: $e);
        }

        if ($response->status() === 401) {
            throw new EngineUnavailable('The engine refused the admin token (OPERATOR_ENGINE_ADMIN_TOKEN).');
        }
        if ($response->status() === 204) {
            return [];
        }
        if ($response->failed()) {
            /** @var mixed $message */
            $message = $response->json('error.message');
            throw new EngineRequestFailed(is_string($message) ? $message : "The engine answered {$response->status()}.", $response->status());
        }

        /** @var array<string, mixed> */
        return $response->json() ?? [];
    }
}
