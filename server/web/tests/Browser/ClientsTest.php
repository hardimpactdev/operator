<?php

use App\Models\User;
use Illuminate\Support\Facades\Http;
use Tests\Feature\EngineFakes;

it('redirects legacy client management to the current server page', function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']);
    Http::fake(['engine.test/admin/status' => Http::response(EngineFakes::status())]);
    $this->actingAs(User::factory()->operator()->create());

    // Legacy token management remains covered by Feature/ClientsTest.php.
    visit('/clients')
        ->assertPathIs('/server')
        ->assertSee('Server')
        ->assertSee('Add device')
        ->assertDontSee('Add client')
        ->assertNoJavaScriptErrors();
});
