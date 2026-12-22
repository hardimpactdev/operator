<?php

declare(strict_types=1);

// The kit's defaults, except force_https: the Operator server is often reached over plain HTTP on a
// LAN or WireGuard address, so FORCE_HTTPS=false turns it off.
return [
    'defaults' => [
        'strict_models' => true,
        'auto_eager_load' => true,
        'immutable_dates' => true,
        'force_https' => (bool) env('FORCE_HTTPS', true),
        'prohibit_destructive_commands' => true,
        'aggressive_prefetching' => true,
        'prevent_stray_requests' => true,
        'fake_sleep' => true,
        'default_password_rules' => true,
    ],
];
