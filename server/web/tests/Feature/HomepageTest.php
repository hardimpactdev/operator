<?php

use App\Models\User;
use App\Providers\ToolbarConfigProvider;
use NckRtl\Toolbar\Toolbar;

it('sends guests from the start page to the login page', function () {
    $this->get('/')->assertRedirect('/dashboard/');
    $this->get('/dashboard')->assertRedirect('/login');
});

it('sends signed-in users from the start page to the overview', function () {
    $this->actingAs(User::factory()->create())
        ->get('/')
        ->assertRedirect('/dashboard/');
});

it('serves the Agentation runtime alongside the toolbar', function () {
    app(Toolbar::class)->config->enabledInConsole = true;

    $this->get('/login')
        ->assertSuccessful()
        ->assertSee('/_toolbar-agentation/agentation.js', escape: false);
})->skip(
    fn (): bool => ! ToolbarConfigProvider::agentationAddonInstalled(),
    'nckrtl/laravel-toolbar-agentation is an optional local addon.',
);
