<?php

declare(strict_types=1);

use App\Services\Engine\Addresses;
use Illuminate\Http\Request;

it('shows only configured addresses by default', function (): void {
    config(['operator.addresses' => ['operator' => '192.0.2.7:12330', 'openai' => '', 'diction_gateway' => null]]);

    expect(Addresses::for(Request::create('http://gpuhost.lan:12332/')))->toBe([
        'operator' => '192.0.2.7:12330',
        'openai' => null,
        'diction_gateway' => null,
    ]);
});

it('fills unset addresses from the request host when asked', function (): void {
    config([
        'operator.addresses' => ['operator' => null, 'openai' => null, 'diction_gateway' => null],
        'operator.addresses_from_request' => true,
        'operator.ports' => ['operator' => 12330, 'openai' => 12331],
    ]);

    expect(Addresses::for(Request::create('http://198.51.100.20:12332/')))->toBe([
        'operator' => '198.51.100.20:12330',
        'openai' => 'http://198.51.100.20:12331',
        'diction_gateway' => null,
    ]);
});

it('keeps configured addresses over the request host', function (): void {
    config([
        'operator.addresses' => ['operator' => 'gpuhost:12330', 'openai' => null, 'diction_gateway' => null],
        'operator.addresses_from_request' => true,
    ]);

    expect(Addresses::for(Request::create('http://192.0.2.7:12332/'))['operator'])->toBe('gpuhost:12330');
});
