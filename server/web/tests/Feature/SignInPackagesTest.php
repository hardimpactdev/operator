<?php

declare(strict_types=1);

use Illuminate\Support\Facades\File;
use Symfony\Component\Finder\Finder;

it('pins both Keyring packages to the same exact version', function (): void {
    $composer = File::json(base_path('composer.json'));
    $node = File::json(base_path('package.json'));
    $version = $composer['require']['keyring/keyring'];

    expect($version)->toMatch('/^\d+\.\d+\.\d+$/')
        ->and($node['dependencies']['@keyringjs/keyring'])->toBe($version)
        ->and(collect(File::json(base_path('composer.lock'))['packages'])->firstWhere('name', 'keyring/keyring')['version'])->toBe('v'.$version)
        ->and(File::get(base_path('bun.lock')))->toContain("\"@keyringjs/keyring@{$version}\"");
});

it('keeps nothing of the old sign-in packages', function (): void {
    // Wayfinder generates these from the routes; they are not in Git.
    $generated = ['js/actions', 'js/routes', 'js/wayfinder'];
    $files = [
        base_path('composer.json'), base_path('package.json'),
        ...array_map(fn ($file): string => $file->getPathname(), iterator_to_array(
            Finder::create()->files()->in([app_path(), config_path(), base_path('routes'), resource_path()])->exclude($generated), false,
        )),
    ];

    $found = array_filter($files, fn (string $path): bool => preg_match('/fortify|laravel[\/\\\\]passkeys|tfa-?confirmation/i', File::get($path)) === 1);

    expect(count($files))->toBeGreaterThan(100)->and($found)->toBe([]);
});
