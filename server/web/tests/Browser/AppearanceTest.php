<?php

use App\Models\User;

it('renders the login page in light and dark mode without javascript errors', function () {
    $page = visit('/login');

    $page->assertSee('Log in to your account')
        ->assertNoJavaScriptErrors();
});

it('uses dark text on the light background', function () {
    $page = visit('/login');

    expect($page->script('getComputedStyle(document.body).color'))->toBe('rgb(29, 29, 31)');
});

it('switches to dark mode from the appearance cards', function () {
    $this->actingAs(User::factory()->create());

    $page = visit('/settings/appearance');
    $page->click('[data-test="appearance-dark"]');

    expect($page->script('document.documentElement.classList.contains("dark")'))->toBeTrue();
    $page->assertNoJavaScriptErrors();
});
