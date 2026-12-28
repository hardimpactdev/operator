<?php

declare(strict_types=1);

use App\Actions\Teams\CreateTeam;
use App\Enums\TeamRole;
use App\Models\Device;
use App\Models\DeviceAuthorization;
use App\Models\DevicePairing;
use App\Models\Team;
use App\Models\User;
use Illuminate\Routing\Middleware\ThrottleRequests;
use Inertia\Testing\AssertableInertia as Assert;

function deviceTeam(User $owner, string $name = 'Acme'): Team
{
    return app(CreateTeam::class)->handle($owner, $name);
}

/** @return array{device_code: string, user_code: string} */
function requestSignIn(string $key = 'mac-hardware-hash-0001', string $name = "Nick's MacBook", string $platform = 'mac'): array
{
    return test()->postJson('/api/devices/authorize', ['name' => $name, 'platform' => $platform, 'device_key' => $key])
        ->assertOk()->json();
}

/** Signs a device in through the whole flow and returns its token. */
function signInDevice(User $user, Team $team, string $key = 'mac-hardware-hash-0001'): string
{
    $codes = requestSignIn($key);
    test()->actingAs($user)->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id])->assertRedirect();

    return test()->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertOk()->json('token');
}

it('signs a device in with the device-code flow', function () {
    $user = User::factory()->create(['name' => 'Nick']);
    $team = deviceTeam($user);
    $codes = requestSignIn();

    expect($codes)->toHaveKeys(['device_code', 'user_code', 'verification_uri', 'verification_uri_complete', 'expires_in', 'interval'])
        ->and($codes['user_code'])->toMatch('/^[A-Z]{4}-[A-Z]{4}$/');
    $this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertStatus(400)->assertJson(['error' => 'authorization_pending']);

    $this->actingAs($user)->get("/device?code={$codes['user_code']}")->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('device/approve')->where('request.name', "Nick's MacBook")->where('request.open', true));
    $this->actingAs($user)->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id])->assertRedirect();

    config(['operator.addresses.operator' => '192.0.2.7:12330', 'operator.addresses.openai' => 'http://192.0.2.7:12331']);
    $token = $this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertOk()
        ->assertJson(['user' => 'Nick', 'team' => 'Acme', 'addresses' => ['192.0.2.7:12330'], 'openai' => 'http://192.0.2.7:12331'])->json('token');
    expect($token)->toStartWith('drd_');
    $this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertStatus(400)->assertJson(['error' => 'invalid_grant']);

    $this->getJson('/api/devices/me', ['Authorization' => "Bearer {$token}"])->assertOk()->assertJson(['team' => 'Acme']);
    $this->getJson('/api/devices/me', ['Authorization' => 'Bearer drd_wrong'])->assertStatus(401);
    expect(Device::firstOrFail()->token_hash)->toBe(hash('sha256', $token));
});

it('sends an iphone back to the app after sign-in', function () {
    $user = User::factory()->create();
    $team = deviceTeam($user);
    $codes = requestSignIn('iphone-device-key-0001', "Nick's iPhone", 'ios');

    $this->actingAs($user)
        ->withHeaders(['X-Inertia' => 'true'])
        ->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id])
        ->assertStatus(409)
        ->assertHeader('X-Inertia-Location', 'operator://signin');

    expect($this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertOk()->json('token'))->toStartWith('drd_');
});

it('answers denied and expired requests', function () {
    $user = User::factory()->create();
    deviceTeam($user);
    $denied = requestSignIn();
    $this->actingAs($user)->post("/device/{$denied['user_code']}/deny")->assertRedirect();
    $this->postJson('/api/devices/token', ['device_code' => $denied['device_code']])->assertJson(['error' => 'access_denied']);

    $expired = requestSignIn('mac-hardware-hash-0002');
    DeviceAuthorization::where('user_code', $expired['user_code'])->update(['expires_at' => now()->subMinute()]);
    $this->postJson('/api/devices/token', ['device_code' => $expired['device_code']])->assertJson(['error' => 'expired_token']);
    $this->actingAs($user)->post("/device/{$expired['user_code']}/approve", ['team_id' => $user->current_team_id])->assertStatus(410);
});

it('signs in only to teams you belong to', function () {
    $user = User::factory()->create();
    deviceTeam($user);
    $other = deviceTeam(User::factory()->create(), 'Elsewhere');
    $codes = requestSignIn();

    $this->actingAs($user)->post("/device/{$codes['user_code']}/approve", ['team_id' => $other->id])->assertForbidden();
});

it('allows ten devices per user, but restores a known device', function () {
    $this->withoutMiddleware(ThrottleRequests::class); // twelve sign-ins in a row
    $user = User::factory()->create();
    $team = deviceTeam($user);
    foreach (range(1, Device::LIMIT) as $i) {
        signInDevice($user, $team, "device-key-number-{$i}");
    }

    $codes = requestSignIn('device-key-number-11');
    $this->actingAs($user)->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id])->assertSessionHasErrors('device');
    expect($user->pairedDevices()->count())->toBe(Device::LIMIT);

    signInDevice($user, $team, 'device-key-number-3');
    expect($user->pairedDevices()->count())->toBe(Device::LIMIT);
});

it('signs out from the device and comes back with its usage on the next sign-in', function () {
    $user = User::factory()->create();
    $team = deviceTeam($user);
    $token = signInDevice($user, $team);
    $device = Device::firstOrFail();
    $device->forceFill(['dictations' => 12, 'audio_seconds' => 48.5])->save();

    $this->postJson('/api/devices/sign-out', [], ['Authorization' => "Bearer {$token}"])->assertOk();
    $this->getJson('/api/devices/me', ['Authorization' => "Bearer {$token}"])->assertStatus(401);
    expect(Device::withTrashed()->find($device->id)->trashed())->toBeTrue();

    $again = signInDevice($user, $team);
    $restored = Device::findByToken($again);
    expect($restored->id)->toBe($device->id)->and($restored->dictations)->toBe(12)->and($restored->trashed())->toBeFalse();
});

it('lists your devices, signed-out ones too, and signs out only your own', function () {
    $user = User::factory()->create();
    $team = deviceTeam($user);
    signInDevice($user, $team, 'device-key-number-1');
    signInDevice($user, $team, 'device-key-number-2');
    Device::where('device_key', 'device-key-number-2')->firstOrFail()->signOut();
    $stranger = User::factory()->create();
    signInDevice($stranger, deviceTeam($stranger, 'Theirs'), 'device-key-stranger');

    Device::where('device_key', 'device-key-number-1')->update(['dictations' => 3, 'audio_seconds' => 90]);
    Device::withTrashed()->where('device_key', 'device-key-number-2')->update(['dictations' => 1, 'audio_seconds' => 30]);
    $this->actingAs($user)->get('/devices')->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('devices/Index')->has('devices', 2)
            ->where('devices.0.signedOut', false)->where('devices.1.signedOut', true)
            ->where('stats.signedIn', 1)->where('stats.limit', 10)->where('stats.dictations', 4)
            ->where('stats.audioSeconds', 120)->where('stats.mostUsed.name', "Nick's MacBook"));
    $this->actingAs($user)->get('/settings/devices')->assertRedirect('/devices');

    $mine = Device::where('device_key', 'device-key-number-1')->firstOrFail();
    $theirs = Device::where('device_key', 'device-key-stranger')->firstOrFail();
    $this->actingAs($user)->delete("/devices/{$theirs->id}")->assertNotFound();
    $this->actingAs($user)->delete("/devices/{$mine->id}")->assertRedirect();
    expect($mine->fresh()->trashed())->toBeTrue();
});

it('shows members\' devices to admins, who can sign them out', function () {
    $owner = User::factory()->create();
    $team = deviceTeam($owner);
    $member = User::factory()->create();
    $team->memberships()->create(['user_id' => $member->id, 'role' => TeamRole::Member]);
    signInDevice($member, $team, 'member-device-key-01');
    $device = Device::firstOrFail();
    $owner->switchTeam($team);
    $member->switchTeam($team);

    $this->actingAs($owner)->get('/settings/team')
        ->assertInertia(fn (Assert $page) => $page->has("memberDevices.{$member->id}", 1));
    $this->actingAs($member)->get('/settings/team')
        ->assertInertia(fn (Assert $page) => $page->where('memberDevices', []));
    $this->actingAs($member)->delete("/settings/team/members/{$member->id}/devices/{$device->id}")->assertForbidden();

    $this->actingAs($owner)->delete("/settings/team/members/{$member->id}/devices/{$device->id}")->assertRedirect();
    expect($device->fresh()->trashed())->toBeTrue();
});

it('signs out a removed member\'s devices in that team', function () {
    $owner = User::factory()->create();
    $team = deviceTeam($owner);
    $member = User::factory()->create();
    $team->memberships()->create(['user_id' => $member->id, 'role' => TeamRole::Member]);
    $token = signInDevice($member, $team, 'member-device-key-01');
    $owner->switchTeam($team);

    $this->actingAs($owner)->delete("/settings/team/members/{$member->id}")->assertRedirect();
    $this->getJson('/api/devices/me', ['Authorization' => "Bearer {$token}"])->assertStatus(401);
});

it('signs out devices unused for 90 days', function () {
    $user = User::factory()->create();
    $team = deviceTeam($user);
    signInDevice($user, $team, 'device-key-number-1');
    signInDevice($user, $team, 'device-key-number-2');
    Device::where('device_key', 'device-key-number-1')->update(['last_used_at' => now()->subDays(Device::IDLE_DAYS + 1)]);

    $this->artisan('devices:prune')->assertSuccessful();
    expect(Device::count())->toBe(1)->and(Device::withTrashed()->count())->toBe(2);
});

it('prunes old pairings and keeps active and recently expired links', function () {
    $user = User::factory()->create();
    $team = deviceTeam($user);
    foreach ([now()->subDays(2), now()->subMinute(), now()->addMinutes(10)] as $expiry) {
        $pairing = new DevicePairing;
        $pairing->forceFill(['user_id' => $user->id, 'team_id' => $team->id,
            'code_hash' => hash('sha256', $expiry->toISOString()), 'expires_at' => $expiry])->save();
    }

    $this->artisan('devices:prune')->assertSuccessful();
    expect(DevicePairing::count())->toBe(2)
        ->and(DevicePairing::where('expires_at', '<', now()->subDay())->exists())->toBeFalse();
});

it('rate limits device approval page and decisions', function (string $method, string $path) {
    $user = User::factory()->create();
    $this->actingAs($user);
    for ($attempt = 0; $attempt < 20; $attempt++) {
        $this->call($method, $path)->assertStatus($method === 'GET' ? 200 : 404);
    }
    $this->call($method, $path)->assertStatus(429);
})->with([
    'page' => ['GET', '/device'],
    'approve' => ['POST', '/device/AAAA-BBBB/approve'],
    'deny' => ['POST', '/device/AAAA-BBBB/deny'],
]);

it('keeps paired devices and trusted browsers apart', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'Acme');
    $this->post('/login', ['email' => $user->email, 'password' => 'password'])->assertRedirect('/dashboard');
    $codes = $this->postJson('/api/devices/authorize', ['name' => 'My Mac', 'platform' => 'mac', 'device_key' => 'device-key-separate-1'])->json();
    $this->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id])->assertRedirect();
    $token = $this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertOk()->json('token');

    // The browser is Keyring's, the app is not.
    expect($user->devices()->count())->toBe(1)
        ->and($user->pairedDevices()->pluck('name')->all())->toBe(['My Mac'])
        ->and($this->getJson(route('keyring.devices.index'))->assertOk()->json('devices.*.name'))->toHaveCount(1)->not->toContain('My Mac');
    $this->get('/devices')->assertInertia(fn (Assert $page) => $page->has('devices', 1)->where('devices.0.name', 'My Mac'));

    // Forgetting every browser leaves the app signed in.
    $this->deleteJson(route('keyring.devices.destroy', $user->devices()->sole()->id))->assertOk();
    $this->withToken($token)->getJson('/api/devices/me')->assertOk()->assertJson(['device' => ['name' => 'My Mac']]);
});
