<?php

declare(strict_types=1);

use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;
use Illuminate\Support\Facades\Http;

beforeEach(fn () => config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'engine-secret']));

/** @return array{0: Device, 1: string} */
function engineDevice(): array
{
    $user = User::factory()->create(['name' => 'Nick']);
    $team = app(CreateTeam::class)->handle($user, 'Acme');
    $device = new Device(['user_id' => $user->id, 'team_id' => $team->id, 'device_key' => 'engine-api-device-01']);
    $device->forceFill(['name' => "Nick's MacBook", 'platform' => 'mac'])->save();

    return [$device, $device->issueToken()];
}

it('tells the engine who a device token belongs to', function () {
    [$device, $token] = engineDevice();

    $this->postJson('/internal/devices/authenticate', ['token' => $token])->assertUnauthorized();
    $this->postJson('/internal/devices/authenticate', ['token' => $token], ['Authorization' => 'Bearer wrong'])->assertUnauthorized();

    $this->postJson('/internal/devices/authenticate', ['token' => $token], ['Authorization' => 'Bearer engine-secret'])
        ->assertOk()
        ->assertJson(['device_id' => $device->id, 'name' => "Nick's MacBook", 'user' => 'Nick', 'team' => 'Acme', 'user_id' => $device->user_id]);
    $this->postJson('/internal/devices/authenticate', ['token' => 'drd_unknown'], ['Authorization' => 'Bearer engine-secret'])
        ->assertNotFound();
});

it('adds the usage the engine measured, also for signed-out devices', function () {
    [$device] = engineDevice();
    $usage = ['items' => [['device_id' => $device->id, 'dictations' => 2, 'audio_seconds' => 7.5]]];

    $this->postJson('/internal/devices/usage', $usage, ['Authorization' => 'Bearer engine-secret'])->assertOk();
    $device->delete();
    $this->postJson('/internal/devices/usage', $usage, ['Authorization' => 'Bearer engine-secret'])->assertOk();

    $device = Device::withTrashed()->findOrFail($device->id);
    expect($device->dictations)->toBe(4)->and($device->audio_seconds)->toBe(15.0)->and($device->last_used_at)->not->toBeNull();
});

it('asks the engine to drop a device that signs out', function () {
    Http::fake(['engine.test/*' => Http::response(['ok' => true])]);
    [$device, $token] = engineDevice();

    $device->signOut();

    Http::assertSent(fn ($request) => $request->url() === "http://engine.test/admin/devices/{$device->id}/disconnect"
        && $request->hasHeader('Authorization', 'Bearer engine-secret'));
    expect(Device::findByToken($token))->toBeNull();
});
