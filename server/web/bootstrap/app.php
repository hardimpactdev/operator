<?php

use App\Http\Middleware\EnsureCurrentTeam;
use App\Http\Middleware\GenerateAndSetCspNonce;
use App\Http\Middleware\HandleAppearance;
use App\Http\Middleware\HandleInertiaRequests;
use App\Support\Csp\AddCspHeaders;
use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        commands: __DIR__.'/../routes/console.php',
        health: '/up',
    )
    ->withMiddleware(function (Middleware $middleware): void {
        $middleware->trustProxies(at: '*');

        // Devices (DeviceSignInController) and the engine (/internal) use bearer tokens, not sessions.
        $middleware->validateCsrfTokens(except: ['api/devices/*', 'internal/*']);

        $middleware->encryptCookies(except: [
            'appearance',
        ]);

        $middleware->web(append: [
            HandleAppearance::class,
            EnsureCurrentTeam::class,
            HandleInertiaRequests::class,
            GenerateAndSetCspNonce::class,
            AddCspHeaders::class,
        ]);
    })
    ->withExceptions(function (Exceptions $exceptions): void {
        //
    })->create();
