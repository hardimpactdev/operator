<?php

declare(strict_types=1);

namespace App\Services\Engine;

use Illuminate\Http\Request;

/** What the UI tells people to enter in their apps (config/operator.php "addresses"). */
final class Addresses
{
    /** @return array{operator: ?string, openai: ?string, diction_gateway: ?string} */
    public static function for(Request $request): array
    {
        $configured = fn (string $key): ?string => self::filled(config("operator.addresses.{$key}"));
        $addresses = [
            'operator' => $configured('operator'),
            'openai' => $configured('openai'),
            'diction_gateway' => $configured('diction_gateway'),
        ];

        if (config('operator.addresses_from_request')) {
            $host = $request->getHost();
            $addresses['operator'] ??= $host.':'.config()->integer('operator.ports.operator');
            $addresses['openai'] ??= 'http://'.$host.':'.config()->integer('operator.ports.openai');
        }

        return $addresses;
    }

    private static function filled(mixed $value): ?string
    {
        return is_string($value) && $value !== '' ? $value : null;
    }
}
