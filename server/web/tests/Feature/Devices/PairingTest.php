<?php

use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\DevicePairing;
use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;

function newPairing(User $user): DevicePairing
{
    app(CreateTeam::class)->handle($user, 'Pairing team');
    test()->actingAs($user)->post('/devices/pairings', ['name' => 'My named iPhone'])->assertRedirect();

    return DevicePairing::latest('id')->firstOrFail();
}

function pairingBody(string $code, string $key = 'iphone-pairing-key-1234'): array
{
    return ['code' => $code, 'name' => 'My iPhone', 'platform' => 'ios', 'device_key' => $key];
}

it('creates a private QR for the current user and team', function () {
    $user = User::factory()->create();
    $pairing = newPairing($user);
    expect($pairing->getRawOriginal('code'))->not->toBe($pairing->code);
    $this->get('/devices?pairing='.$pairing->id)->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('devices/Index')
            ->where('pairing.team', 'Pairing team')->where('pairing.connected', false)
            ->where('pairing.name', 'My named iPhone')
            ->where('pairing.pairingUrl', url('/pair').'#code='.$pairing->code));
    $this->actingAs(User::factory()->create())->get('/devices/pairings/'.$pairing->id)->assertNotFound();
});

it('redeems a pairing once and issues an ordinary device token', function () {
    $user = User::factory()->create();
    $pairing = newPairing($user);
    $body = pairingBody($pairing->code);
    auth()->logout();
    $result = $this->postJson('/api/devices/pair', $body)->assertSuccessful();
    $device = Device::findByToken($result->json('token'));
    expect($device->user_id)->toBe($user->id)->and($device->team_id)->toBe($pairing->team_id)->and($device->name)->toBe('My named iPhone')
        ->and($pairing->fresh()->code)->toBeNull()->and($pairing->fresh()->device_id)->toBe($device->id);
    $this->postJson('/api/devices/pair', $body)->assertBadRequest()->assertJson(['error' => 'invalid_pairing']);
    expect(Device::count())->toBe(1)->and(Device::findByToken($result->json('token')))->not->toBeNull();
});

it('rejects expired and unknown pairings without creating a device', function () {
    $pairing = newPairing(User::factory()->create());
    $code = $pairing->code;
    $this->travel(11)->minutes();
    $this->postJson('/api/devices/pair', pairingBody($code))->assertBadRequest();
    $this->postJson('/api/devices/pair', pairingBody(str_repeat('x', 48)))->assertBadRequest();
    expect(Device::count())->toBe(0);
});

it('keeps the QR usable if the device limit prevents sign-in', function () {
    $user = User::factory()->create();
    $pairing = newPairing($user);
    for ($i = 0; $i < Device::LIMIT; $i++) {
        (new Device)->forceFill(['user_id' => $user->id, 'team_id' => $pairing->team_id, 'name' => 'Device '.$i, 'platform' => 'ios', 'device_key' => 'existing-device-key-'.$i])->save();
    }
    $this->postJson('/api/devices/pair', pairingBody($pairing->code))->assertUnprocessable();
    expect($pairing->fresh()->consumed_at)->toBeNull()->and(Device::count())->toBe(Device::LIMIT);
});

it('does not pair into a team the account has left', function () {
    $user = User::factory()->create();
    $pairing = newPairing($user);
    $user->teamMemberships()->where('team_id', $pairing->team_id)->delete();
    $this->postJson('/api/devices/pair', pairingBody($pairing->code))->assertNotFound();
    expect(Device::count())->toBe(0);
});

it('requires a device name before generating a pairing', function () {
    $user = User::factory()->create();
    app(CreateTeam::class)->handle($user, 'Pairing team');
    $this->actingAs($user)->post('/devices/pairings', ['name' => ''])->assertSessionHasErrors('name');
    expect(DevicePairing::count())->toBe(0);
});
