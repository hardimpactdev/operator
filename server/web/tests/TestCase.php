<?php

namespace Tests;

use Illuminate\Contracts\Auth\Authenticatable;
use Illuminate\Foundation\Testing\TestCase as BaseTestCase;
use Illuminate\Support\Facades\Http;
use Keyring\Testing\InteractsWithKeyring;

abstract class TestCase extends BaseTestCase
{
    use InteractsWithKeyring;

    /** Values phpunit.xml forces. PHPUnit sets them with putenv() and $_ENV only. */
    private const ISOLATED = [
        'APP_ENV', 'CACHE_STORE', 'DB_CONNECTION', 'DB_DATABASE', 'DB_URL', 'MAIL_MAILER',
        'QUEUE_CONNECTION', 'SESSION_DRIVER', 'OPERATOR_ENGINE_ADMIN_URL', 'OPERATOR_ENGINE_ADMIN_TOKEN',
        'OPERATOR_ENGINE_ADMIN_TOKEN_FILE',
    ];

    public function createApplication()
    {
        // Laravel's env() reads $_SERVER first, so a live value from the shell would still win.
        foreach (self::ISOLATED as $key) {
            $_SERVER[$key] = $_ENV[$key] = (string) getenv($key);
        }

        // A unique path that does not exist: a cached config (with live credentials) from the
        // checkout is never loaded into a test.
        $path = dirname(__DIR__).'/storage/framework/cache/test-config-'.bin2hex(random_bytes(8)).'.php';
        putenv("APP_CONFIG_CACHE={$path}");
        $_ENV['APP_CONFIG_CACHE'] = $_SERVER['APP_CONFIG_CACHE'] = $path;

        return parent::createApplication();
    }

    protected function setUp(): void
    {
        parent::setUp();

        // Tests never reach a real engine or other service; fake every request with Http::fake().
        Http::preventStrayRequests();
    }

    /**
     * Act as the user in a browser of their own. Keyring ends a session that changes hands, so a test
     * that switches users needs a new one.
     */
    public function actingAs(Authenticatable $user, $guard = null)
    {
        $current = auth()->guard($guard)->user();
        if ($current !== null && $current->getAuthIdentifier() !== $user->getAuthIdentifier()) {
            $this->flushSession();
        }

        return parent::actingAs($user, $guard);
    }
}
