<?php

declare(strict_types=1);

namespace App\Http\Middleware;

use App\Services\Engine\Engine;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

/** /internal/*: only the engine, with its admin token as bearer. */
class AuthenticateEngine
{
    public function __construct(private readonly Engine $engine) {}

    public function handle(Request $request, Closure $next): Response
    {
        $expected = $this->engine->adminToken();
        $given = (string) $request->bearerToken();
        abort_if($expected === '' || ! hash_equals($expected, $given), 401);

        return $next($request);
    }
}
