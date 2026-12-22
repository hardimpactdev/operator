<?php

use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;
use Illuminate\Support\Facades\Http;
use Inertia\Testing\AssertableInertia as Assert;
use Tests\Feature\EngineFakes;

beforeEach(fn () => config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret']));

it('redirects guests to the login page', function () {
    $this->get('/server')->assertRedirect('/login');
});

it('shows the engine status and devices', function () {
    Http::fake([
        'engine.test/admin/status' => Http::response(EngineFakes::status()),
        'engine.test/admin/clients' => Http::response(['clients' => [EngineFakes::client()]]),
    ]);

    $this->actingAs(User::factory()->operator()->create())
        ->get('/server')
        ->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page
            ->component('server/Show')
            ->where('status.server', 'gpuhost')
            ->where('status.today.requests', 312)
            ->where('status.today.audio_seconds', 2460)
            ->where('status.performance.window_seconds', 900)
            ->where('status.performance.calls.0.kind', 'transcribe')
            ->where('status.performance.calls.1.errors', 1)
            ->has('devices', 0)
            ->missing('clients')
            ->where('engineError', null));
});

it('reads the admin token from a file when no value is set', function () {
    $file = tempnam(sys_get_temp_dir(), 'admin');
    file_put_contents($file, "from-file\n");
    config(['operator.engine.admin_token' => null, 'operator.engine.admin_token_file' => $file]);
    Http::fake(['*' => Http::response(['clients' => []])]);

    $this->actingAs(User::factory()->operator()->create())->get('/server')->assertSuccessful();

    Http::assertSent(fn ($request) => $request->hasHeader('Authorization', 'Bearer from-file'));
});

it('shows a refused admin token as an engine error', function () {
    Http::fake(['*' => Http::response(['error' => ['message' => 'wrong or missing admin token']], 401)]);

    $this->actingAs(User::factory()->operator()->create())
        ->get('/server')
        ->assertInertia(fn (Assert $page) => $page->where('status', null)->where('engineError', 'The engine refused the admin token (OPERATOR_ENGINE_ADMIN_TOKEN).'));
});

it('changes the model precision through the engine', function () {
    Http::fake(['engine.test/admin/settings' => Http::response(['weights' => ['mode' => 'int8'], 'restart' => true])]);

    $this->actingAs(User::factory()->operator()->create())
        ->put('/server/precision', ['weights' => 'int8'])
        ->assertRedirect()
        ->assertSessionHas('toast.message', 'Saved. The server restarts to load the models; devices use their local models for about a minute.');
    Http::assertSent(fn ($request) => $request->method() === 'PUT' && $request->url() === 'http://engine.test/admin/settings' && $request['weights'] === 'int8');
});

it('refuses unknown precisions and non-operators', function () {
    Http::fake();
    $this->actingAs(User::factory()->operator()->create())->put('/server/precision', ['weights' => 'fp4'])->assertSessionHasErrors('weights');
    $this->actingAs(User::factory()->create())->put('/server/precision', ['weights' => 'int8'])->assertForbidden();
    Http::assertNothingSent();
});

it('shows the precision the engine runs', function () {
    Http::fake([
        'engine.test/admin/status' => Http::response(EngineFakes::status()),
        'engine.test/admin/clients' => Http::response(['clients' => []]),
    ]);
    $this->actingAs(User::factory()->operator()->create())->get('/server')
        ->assertInertia(fn (Assert $page) => $page->where('status.weights.active', 'bf16')->where('status.weights.mode', 'auto'));
});

it('shows only your signed-in devices and keeps them visible when the engine is offline', function () {
    $user = User::factory()->operator()->create();
    $team = app(CreateTeam::class)->handle($user, 'Personal');
    $device = new Device;
    $device->forceFill([
        'user_id' => $user->id, 'team_id' => $team->id, 'name' => 'My Mac',
        'platform' => 'mac', 'device_key' => 'private-device-key', 'token_hash' => 'private-hash',
        'dictations' => 42, 'audio_seconds' => 120, 'last_used_at' => now(),
    ])->save();
    $signedOut = $device->replicate()->forceFill(['device_key' => 'old-key', 'name' => 'Old Mac', 'token_hash' => null]);
    $signedOut->save();
    $signedOut->delete();
    $other = User::factory()->create();
    $foreign = $device->replicate()->forceFill(['user_id' => $other->id, 'device_key' => 'other-key', 'name' => 'Other Mac', 'token_hash' => null]);
    $foreign->save();
    Http::fake(['*' => Http::response(['error' => ['message' => 'wrong token']], 401)]);

    $this->actingAs($user)->get('/server')->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page
            ->component('server/Show')->where('status', null)
            ->has('devices', 1)->where('devices.0.name', 'My Mac')
            ->where('devices.0.team', 'Personal')->where('devices.0.dictations', 42)
            ->where('devices.0.audioSeconds', 120)->where('devices.0.signedOut', false)
            ->missing('devices.0.token_hash')->missing('devices.0.device_key')
            ->missing('clients'));
});
