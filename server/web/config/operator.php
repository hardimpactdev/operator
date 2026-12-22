<?php

declare(strict_types=1);

/*
 * The Operator server's engine (server/engine) and the addresses its clients use. The web UI reads
 * and changes clients only through the engine's admin API (server/README.md "Clients").
 */
return [
    'engine' => [
        // The admin API; the engine listens on 127.0.0.1:12339 by default.
        'admin_url' => env('OPERATOR_ENGINE_ADMIN_URL', 'http://127.0.0.1:12339'),
        // The admin token: this value, else the file (the engine's <data>/admin-token).
        'admin_token' => env('OPERATOR_ENGINE_ADMIN_TOKEN'),
        'admin_token_file' => env('OPERATOR_ENGINE_ADMIN_TOKEN_FILE'),
        'timeout' => (float) env('OPERATOR_ENGINE_TIMEOUT', 3),
    ],

    // What the UI tells people to enter in their apps. Empty values hide that address.
    'addresses' => [
        'operator' => env('OPERATOR_ADDRESS_OPERATOR'),          // e.g. 192.0.2.7:12330
        'openai' => env('OPERATOR_ADDRESS_OPENAI'),        // e.g. http://192.0.2.7:12331
        'diction_gateway' => env('OPERATOR_ADDRESS_DICTION_GATEWAY'), // e.g. http://192.0.2.7:8081
    ],

    // Unset Operator and OpenAI addresses follow the host the browser used, with the engine's ports
    // (the Docker image turns this on: the UI runs next to the engine).
    'addresses_from_request' => (bool) env('OPERATOR_ADDRESSES_FROM_REQUEST', false),
    'ports' => [
        'operator' => (int) env('OPERATOR_SERVER_PORT', 12330),
        'openai' => (int) env('OPERATOR_SERVER_OPENAI_PORT', 12331),
    ],
];
