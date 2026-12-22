<?php

declare(strict_types=1);

use Illuminate\Support\Facades\Http;

it('runs on in-memory SQLite without engine credentials', function (): void {
    expect(app()->environment())->toBe('testing')
        ->and(config('database.default'))->toBe('sqlite')
        ->and(config('database.connections.sqlite.database'))->toBe(':memory:')
        ->and(config('operator.engine.admin_url'))->toBe('http://engine.test')
        ->and(config('operator.engine.admin_token'))->toBeEmpty()
        ->and(config('operator.engine.admin_token_file'))->toBeEmpty()
        ->and(config('cache.default'))->toBe('array')
        ->and(config('queue.default'))->toBe('sync')
        ->and(config('mail.default'))->toBe('array')
        ->and(config('session.driver'))->toBe('array');
});

it('never loads a cached configuration file', function (): void {
    expect(app()->getCachedConfigPath())->toStartWith(storage_path('framework/cache/test-config-'))
        ->and(app()->configurationIsCached())->toBeFalse();
});

it('blocks HTTP requests the test did not fake', function (): void {
    expect(fn () => Http::get('http://engine.test/admin/status'))->toThrow(RuntimeException::class);
});
