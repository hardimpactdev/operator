<?php

use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;
use Illuminate\Support\Facades\Http;
use Tests\Feature\EngineFakes;

it('shows server audio totals when all callers are signed-in devices', function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']);
    Http::fake([
        'engine.test/admin/status' => Http::response(EngineFakes::status()),
        'engine.test/admin/clients' => Http::response(['clients' => []]),
    ]);
    $this->actingAs(User::factory()->operator()->create());

    visit('/server')
        ->assertSee('41 min')
        ->assertSee('of audio · 312 requests')
        ->assertSee('No devices signed in')
        ->assertNoJavaScriptErrors();
});

it('shows the engine\'s recent model calls', function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']);
    Http::fake([
        'engine.test/admin/status' => Http::response(EngineFakes::status()),
        'engine.test/admin/clients' => Http::response(['clients' => [EngineFakes::client()]]),
    ]);

    $this->actingAs(User::factory()->operator()->create());

    visit('/server')

        ->assertSee('Performance · last 15 minutes')
        ->assertSee('Transcription')
        ->assertSee('Language detection')
        ->assertSee('37 ms')
        ->assertSee('61 ms')
        ->assertNoJavaScriptErrors();
});

it('switches the model precision after a confirmation', function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']);
    Http::fake([
        'engine.test/admin/status' => Http::response(EngineFakes::status()),
        'engine.test/admin/clients' => Http::response(['clients' => []]),
        'engine.test/admin/settings' => Http::response(['weights' => ['mode' => 'int8'], 'restart' => true]),
    ]);

    $this->actingAs(User::factory()->operator()->create());

    visit('/server')
        ->assertSee('Model precision')
        ->assertSee('Running: 16-bit')
        ->click('[data-test="precision-int8"]')
        ->assertSee('the server restarts')
        ->click('[data-test="save-precision"]')
        ->assertSee('Restart the server in 8-bit Dictionary model?')
        ->click('[data-test="confirm-precision"]')
        ->assertSee('The server restarts to load the models')
        ->assertNoJavaScriptErrors();
});

it('shows your devices and opens the device pairing flow', function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']);
    Http::fake(['engine.test/admin/status' => Http::response(EngineFakes::status())]);
    $user = User::factory()->operator()->create();
    $team = app(CreateTeam::class)->handle($user, 'Personal');
    $device = new Device;
    $device->forceFill([
        'user_id' => $user->id, 'team_id' => $team->id, 'name' => 'My Mac',
        'platform' => 'mac', 'device_key' => 'browser-server-mac',
        'dictations' => 42, 'audio_seconds' => 120, 'last_used_at' => now(),
    ])->save();
    $this->actingAs($user);

    visit('/server')->assertSee('My Mac')->assertSee('Personal')
        ->assertSee('1 of your devices signed in')->assertSee('2 min')
        ->assertDontSee('Add client')->assertDontSee('active clients')
        ->click('[data-test="add-device"]')->fill('Device name', 'New iPhone')
        ->click('Generate QR code')->assertSee('Scan this QR code')
        ->assertNoJavaScriptErrors();

    visit('/server')->click('View all')->assertSee('The Operator apps signed in to your account')
        ->assertSee('My Mac')->assertNoJavaScriptErrors();
});
