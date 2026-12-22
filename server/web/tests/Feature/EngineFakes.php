<?php

declare(strict_types=1);

namespace Tests\Feature;

/** Answers of the engine's admin API (server/engine/operator_server/admin_api.py) for Http::fake. */
final class EngineFakes
{
    /** @return array<string, mixed> */
    public static function client(string $id = 'c1', string $name = "Nick's MacBook", string $kind = 'operator', bool $live = true): array
    {
        return [
            'id' => $id, 'name' => $name, 'kind' => $kind, 'token_hint' => 'f8294c',
            'created_at' => 1_791_000_000.0, 'last_seen_at' => 1_791_030_000.0, 'revoked_at' => null, 'environment' => false,
            'live_connections' => $live ? 1 : 0,
            'usage' => ['connections' => 3, 'requests' => 120, 'audio_seconds' => 640.5, 'last_address' => '192.0.2.6', 'days' => []],
        ];
    }

    /** @return array<string, mixed> */
    public static function status(): array
    {
        return [
            'server' => 'gpuhost', 'version' => '0.1.0', 'protocol' => 1, 'uptime_seconds' => 8040,
            'models' => ['speech' => 'cohere-transcribe', 'detector' => 'whisper-turbo', 'decisions' => ['qwen35-4b']],
            'gpu' => ['name' => 'NVIDIA RTX PRO 4000 Blackwell', 'total' => 25_000_000_000, 'free' => 7_000_000_000, 'allocated' => 0, 'reserved' => 0],
            'connections' => 1, 'clients' => 1, 'active_clients' => 1,
            'today' => ['day' => '2026-10-03', 'requests' => 312, 'audio_seconds' => 2460.0],
            'weights' => ['mode' => 'auto', 'active' => 'bf16', 'reason' => 'auto: 25 GB card', 'fixed' => false, 'card_gb' => 25.0],
            'performance' => ['window_seconds' => 900, 'calls' => [
                ['kind' => 'transcribe', 'calls' => 42, 'errors' => 0, 'wait_ms' => ['p50' => 0.1, 'p95' => 3.2], 'run_ms' => ['p50' => 37.4, 'p95' => 61.0]],
                ['kind' => 'detect', 'calls' => 40, 'errors' => 1, 'wait_ms' => ['p50' => 0.1, 'p95' => 0.4], 'run_ms' => ['p50' => 17.2, 'p95' => 18.9]],
            ]],
        ];
    }
}
