<?php

declare(strict_types=1);

it('reads deployment settings and keeps explicit empty values', function (): void {
    $settings = [
        ['OPERATOR_ENGINE_ADMIN_URL', 'engine.admin_url', 'http://new.test', 'http://new.test'],
        ['OPERATOR_ENGINE_ADMIN_TOKEN_FILE', 'engine.admin_token_file', '/new', '/new'],
        ['OPERATOR_ENGINE_TIMEOUT', 'engine.timeout', '9', 9.0],
        ['OPERATOR_ADDRESS_OPERATOR', 'addresses.operator', 'new:12330', 'new:12330'],
        ['OPERATOR_ADDRESS_OPENAI', 'addresses.openai', 'http://new.test', 'http://new.test'],
        ['OPERATOR_SERVER_PORT', 'ports.operator', '12350', 12350],
        ['OPERATOR_SERVER_OPENAI_PORT', 'ports.openai', '12351', 12351],
        ['OPERATOR_ADDRESSES_FROM_REQUEST', 'addresses_from_request', 'true', true],
    ];
    $keys = [...array_column($settings, 0), 'OPERATOR_ENGINE_ADMIN_TOKEN'];
    $beforeServer = $_SERVER;
    $beforeEnv = $_ENV;
    $beforeProcess = [];
    $read = fn (string $path): mixed => data_get(require __DIR__.'/../../config/operator.php', $path);
    try {
        foreach ($keys as $key) {
            $beforeProcess[$key] = getenv($key);
            unset($_SERVER[$key], $_ENV[$key]);
            putenv($key);
        }
        foreach ($settings as [$key, $path, $value, $expected]) {
            $_SERVER[$key] = $value;
            expect($read($path))->toBe($expected);
        }
        $_SERVER['OPERATOR_ENGINE_ADMIN_TOKEN'] = '';
        expect($read('engine.admin_token'))->toBe('');
        $_SERVER['OPERATOR_ENGINE_ADMIN_TOKEN'] = 'null';
        expect($read('engine.admin_token'))->toBeNull();
    } finally {
        $_SERVER = $beforeServer;
        $_ENV = $beforeEnv;
        foreach ($beforeProcess as $key => $value) {
            putenv($value === false ? $key : $key.'='.$value);
        }
    }
});
