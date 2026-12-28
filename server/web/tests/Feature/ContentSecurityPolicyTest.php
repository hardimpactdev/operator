<?php

use App\Models\User;
use App\Support\Csp\Presets\Development;
use Illuminate\Support\Facades\Http;
use Keyring\Models\Authenticator;
use Spatie\Csp\Policy;

function developmentPolicy(): Policy
{
    $policy = new Policy;

    (new Development)->configure($policy);

    return $policy;
}

it('allows the local Vite dev server and Agentation sync server', function (): void {
    expect(developmentPolicy()->getContents())
        ->toContain('http://localhost:*')
        ->toContain('http://127.0.0.1:*')
        ->toContain('ws://localhost:*');
});

it('emits no IPv6 literals, which browsers reject as invalid CSP sources', function (): void {
    expect(developmentPolicy()->getContents())->not->toContain('[');
});

it('stays out of the way in production', function (): void {
    app()->detectEnvironment(fn (): string => 'production');

    expect(developmentPolicy()->isEmpty())->toBeTrue();
});

it('serves every sign-in and settings page without unsafe-eval', function (): void {
    config(['csp.enabled' => true]);
    $expectPolicy = function (string $url): void {
        expect((string) $this->get($url)->assertOk()->headers->get('Content-Security-Policy'))
            ->toContain('script-src')->not->toContain('unsafe-eval');
    };

    array_map($expectPolicy, ['/login', '/register', '/forgot-password', '/reset-password/token?email=sam@example.com', '/pair']);

    $user = User::factory()->create();
    Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();
    $this->post('/login', ['email' => $user->email, 'password' => 'password']);
    $expectPolicy('/login/challenge');

    $this->actingAs(User::factory()->operator()->create());
    Http::fake(['*' => Http::failedConnection()]);
    array_map($expectPolicy, ['/confirm', '/settings/profile', '/settings/security', '/settings/appearance', '/settings/team', '/dashboard', '/devices', '/device', '/transcripts', '/server']);
});
