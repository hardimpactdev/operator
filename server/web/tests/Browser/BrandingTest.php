<?php

it('shows the shared Operator mark on sign-in and uses the Operator favicon', function () {
    $page = visit('/login');

    $page->assertSee('Log in to your account')->assertNoJavaScriptErrors();

    expect($page->script('document.querySelector("svg[viewBox=\"0 0 494 567\"]")?.getBoundingClientRect().height > 0'))->toBeTrue();
    expect($page->script('document.querySelector("svg[viewBox=\"0 0 494 567\"] path")?.getAttribute("stroke")'))->toBe('currentColor');
    expect($page->script('document.querySelector("link[type=\"image/svg+xml\"]")?.getAttribute("href")'))->toBe('/favicon.svg?v='.substr(hash_file('sha256', public_path('favicon.svg')), 0, 12));

    $mark = simplexml_load_file(base_path('../../branding/operator.svg'));
    $favicon = simplexml_load_file(public_path('favicon.svg'));
    expect((string) $favicon->g->path['d'])->toBe((string) $mark->path['d']);
    expect($page->script('document.querySelector("svg[viewBox=\"0 0 494 567\"] path")?.getAttribute("d")'))->toBe((string) $mark->path['d']);
});
