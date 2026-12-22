<?php

declare(strict_types=1);

it('forces HTTPS by default and keeps the kit defaults', function (): void {
    expect(config('launch-laravel.defaults'))
        ->force_https->toBeTrue()
        ->strict_models->toBeTrue()
        ->prohibit_destructive_commands->toBeTrue();
});
