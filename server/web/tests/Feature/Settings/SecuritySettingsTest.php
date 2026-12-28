<?php

declare(strict_types=1);

use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Models\Authenticator;
use Keyring\Testing\VirtualAuthenticator;

it('shows the page', function (): void {
    $this->actingAs(User::factory()->create())->get('/settings/security')->assertOk()->assertInertia(fn (Assert $page) => $page
        ->component('settings/security')
        ->where('authenticators', [])->where('hasPassword', true)->where('asksCurrentPassword', true)
        ->where('asksPasswordToAdd', true)->where('minimumPasswordLength', 15));
});

it('asks for a confirmation before any change, which changes nothing by itself', function (): void {
    $user = User::factory()->create();
    $app = Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create(['name' => 'Phone']);
    $this->actingAs($user);

    $this->postJson(route('keyring.authenticators.store', 'passkey'))->assertStatus(423);
    $this->postJson(route('keyring.authenticators.store', 'recovery'))->assertStatus(423);
    $this->patchJson(route('keyring.authenticators.update', $app->id), ['name' => 'Other'])->assertStatus(423);
    $this->deleteJson(route('keyring.authenticators.destroy', $app->id))->assertStatus(423);

    expect($user->authenticators()->pluck('name')->all())->toBe(['Phone']);
});

it('adds an authenticator app and shows its recovery codes once', function (): void {
    $this->actingAs(User::factory()->create())->freshAt(now());
    $this->postJson(route('keyring.authenticators.store', 'totp'))->assertJsonValidationErrors('password');
    $enrollment = $this->postJson(route('keyring.authenticators.store', 'totp'), ['name' => 'Phone', 'password' => 'password'])->assertOk()->json('enrollment');
    $this->postJson(route('keyring.authenticators.confirm', 'totp'), ['code' => '000000'])->assertJsonValidationErrors('code');
    $this->assertDatabaseEmpty('keyring_authenticators');

    $codes = $this->postJson(route('keyring.authenticators.confirm', 'totp'), ['code' => $this->totpCode($enrollment['secret'])])
        ->assertOk()->assertJson(['authenticator' => ['name' => 'Phone']])->json('recoveryCodes');

    expect($codes)->toHaveCount(8);
    $this->get('/settings/security')->assertInertia(fn (Assert $page) => $page->has('authenticators', 2))
        ->assertDontSee($codes[0])->assertDontSee($enrollment['secret']);
});

it('adds, renames and removes a passkey', function (): void {
    $user = User::factory()->create(['password' => 'seven purple kettles hum']);
    $this->actingAs($user)->freshAt(now());
    $options = $this->postJson(route('keyring.authenticators.store', 'passkey'), ['password' => 'seven purple kettles hum'])->assertOk()->json('enrollment.options');
    $id = $this->postJson(route('keyring.authenticators.confirm', 'passkey'), ['name' => 'Laptop', 'credential' => (new VirtualAuthenticator)->register($options)])
        ->assertOk()->assertJson(['authenticator' => ['factor' => 'passkey', 'name' => 'Laptop']])->json('authenticator.id');
    $passkey = Authenticator::query()->findOrFail($id);

    $passkey->forceFill(['confirmed_at' => now()->subMonth(), 'created_at' => now()->subMonth()])->save();
    $this->actingAs($user->fresh())->verifiedWith($passkey);
    $this->patchJson(route('keyring.authenticators.update', $id), ['name' => 'Work laptop'])->assertOk();
    expect($passkey->fresh()->name)->toBe('Work laptop');

    // The password then protects the account by itself, so it is asked for.
    $this->deleteJson(route('keyring.authenticators.destroy', $id))->assertJsonValidationErrors('password');
    $this->deleteJson(route('keyring.authenticators.destroy', $id), ['password' => 'seven purple kettles hum'])->assertOk()->assertJson(['status' => 'authenticator-removed']);
    $this->assertModelMissing($passkey);
});

it('removes an authenticator app', function (): void {
    $user = User::factory()->create(['password' => 'seven purple kettles hum']);
    $app = Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();

    $this->actingAs($user)->verifiedWith($app)
        ->deleteJson(route('keyring.authenticators.destroy', $app->id), ['password' => 'seven purple kettles hum'])->assertOk();

    $this->assertModelMissing($app);
});

it('replaces the recovery codes only once the new ones are saved', function (): void {
    $user = User::factory()->create();
    $app = Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();
    $old = Authenticator::factory()->recoveryCodes()->established()->for($user, 'authenticatable')->create();
    $this->actingAs($user)->verifiedWith($app);

    expect($this->postJson(route('keyring.authenticators.store', 'recovery'))->assertOk()->json('enrollment.codes'))->toHaveCount(8);
    $this->assertModelExists($old);
    $this->postJson(route('keyring.authenticators.confirm', 'recovery'))->assertOk();
    $this->assertModelMissing($old);
});

it('does not touch another user\'s sign-in methods', function (): void {
    $app = Authenticator::factory()->totp()->established()->for(User::factory()->create(), 'authenticatable')->create();

    $this->actingAs(User::factory()->create())->freshAt(now())->deleteJson(route('keyring.authenticators.destroy', $app->id))->assertNotFound();

    $this->assertModelExists($app);
});
