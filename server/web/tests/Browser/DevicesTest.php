<?php

use App\Actions\Devices\ApproveDevice;
use App\Actions\Teams\CreateTeam;
use App\Models\DeviceAuthorization;
use App\Models\DevicePairing;
use App\Models\User;

/**
 * What an app on another device posts: over HTTP and without the browser's cookies. A request the
 * test makes itself shares its session with the open page, and signs the page out.
 */
function postFromDevice(mixed $page, string $path, array $body): array
{
    $request = json_encode(['method' => 'POST', 'credentials' => 'omit', 'headers' => ['Content-Type' => 'application/json', 'Accept' => 'application/json'], 'body' => json_encode($body)]);

    return $page->script("fetch('{$path}', {$request}).then((response) => response.json())");
}

it('approves a device sign-in in the browser', function () {
    $user = User::factory()->create();
    app(CreateTeam::class)->handle($user, 'Acme');
    $codes = $this->postJson('/api/devices/authorize', ['name' => "Nick's MacBook", 'platform' => 'mac', 'device_key' => 'browser-test-device-1'])->json();
    $this->actingAs($user);

    visit("/device?code={$codes['user_code']}")
        ->assertSee("Sign in Nick's MacBook?")
        ->click('[data-test="approve-device"]')
        ->assertSee("Nick's MacBook is signed in")
        ->assertNoJavaScriptErrors();

    $this->postJson('/api/devices/token', ['device_code' => $codes['device_code']])->assertOk();
});

it('lists your devices and signs one out', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'Acme');
    $codes = $this->postJson('/api/devices/authorize', ['name' => "Nick's iPhone", 'platform' => 'ios', 'device_key' => 'browser-test-device-2'])->json();
    $this->actingAs($user)->post("/device/{$codes['user_code']}/approve", ['team_id' => $team->id]);

    visit('/devices')
        ->assertSee("Nick's iPhone")
        ->assertSee('1 of 10')
        ->assertSee('Signed in')
        ->click('Sign out')
        ->click('[data-test="confirm-sign-out"]')
        ->assertSee('Signed out')
        ->assertSee('0 of 10')
        ->assertNoJavaScriptErrors();
});

it('shows new data without a refresh', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'Acme');
    $this->actingAs($user);

    $page = visit('/devices')->assertDontSee('iPad');

    $codes = postFromDevice($page, '/api/devices/authorize', ['name' => 'iPad', 'platform' => 'ios', 'device_key' => 'browser-test-device-3']);
    app(ApproveDevice::class)->handle(DeviceAuthorization::where('user_code', $codes['user_code'])->firstOrFail(), $user, $team);

    $page->wait(11)
        ->assertSee('iPad')
        ->assertNoJavaScriptErrors();
});

it('adds a device from the devices page', function () {
    $user = User::factory()->create();
    app(CreateTeam::class)->handle($user, 'Acme');
    $codes = $this->postJson('/api/devices/authorize', ['name' => 'New Mac', 'platform' => 'mac', 'device_key' => 'browser-add-device'])->json();
    $this->actingAs($user);

    visit('/devices')
        ->click('Add device')
        ->assertSee('Device name')
        ->click('Enter a code from a device instead')
        ->assertSee('Sign in a device')
        ->type('code', $codes['user_code'])
        ->click('Continue')
        ->assertSee('Sign in New Mac?')
        ->click('[data-test="approve-device"]')
        ->assertSee('New Mac is signed in')
        ->assertNoJavaScriptErrors();

    visit('/devices')->assertSee('New Mac')->assertSee('1 of 10');
});

it('shows the server-generated pairing QR and the phone handoff', function () {
    $user = User::factory()->create();
    app(CreateTeam::class)->handle($user, 'Pairing team');
    $this->actingAs($user);
    $page = visit('/devices')->click('Add device')->assertSee('Device name');
    $page->type('name', 'Named QR iPhone')->click('Generate QR code')->assertSee('Scan this QR code');
    expect($page->script('document.querySelector("svg[aria-label=\"Device pairing QR code\"]")?.getBoundingClientRect().height'))->toBe(240);
    $page->assertNoJavaScriptErrors();
    $pairing = DevicePairing::latest('id')->firstOrFail();
    visit('/pair#code='.$pairing->code)->assertSee('Open Operator')->assertNoJavaScriptErrors();
    expect(postFromDevice($page, '/api/devices/pair', [
        'code' => $pairing->code, 'name' => 'QR iPhone', 'platform' => 'ios',
        'device_key' => 'browser-qr-iphone-key',
    ]))->toHaveKey('token');
    $page->wait(4)->assertSee('Named QR iPhone is connected')->assertNoJavaScriptErrors();
    visit('/devices')->assertSee('Named QR iPhone');
});
