<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Support\Facades\Route;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Models\Authenticator;

beforeEach(function (): void {
    foreach (['fresh' => 'keyring.fresh:15m', 'owner' => 'keyring.owner:15m'] as $name => $middleware) {
        Route::middleware(['web', 'auth', $middleware])->any("/_test/{$name}", fn () => response()->json(['ok' => true]));
    }
});

it('asks for the password again before a sensitive change and before ending access', function (string $url): void {
    $this->actingAs(User::factory()->create());

    $this->postJson($url)->assertStatus(423)->assertJson(['page' => 'confirm']);
    $this->postJson(route('keyring.confirm.verify', 'password'), ['password' => 'wrong-password'])->assertUnprocessable();
    $this->postJson($url)->assertStatus(423);
    $this->postJson(route('keyring.confirm.verify', 'password'), ['password' => 'password'])->assertOk();
    $this->postJson($url)->assertOk();

    $this->travel(16)->minutes();
    $this->postJson($url)->assertStatus(423);
})->with(['/_test/fresh', '/_test/owner']);

it('does not take the password alone from a user with an authenticator app', function (): void {
    $user = User::factory()->create();
    $app = Authenticator::factory()->totp()->established()->for($user, 'authenticatable')->create();
    $this->actingAs($user);

    $this->postJson('/_test/fresh')->assertStatus(423);
    $this->postJson(route('keyring.confirm.verify', 'password'), ['password' => 'password']);
    $this->postJson('/_test/fresh')->assertStatus(423);
    $this->postJson(route('keyring.confirm.verify', 'totp'), ['code' => $this->totpCode($app)])->assertOk();
    $this->postJson('/_test/fresh')->assertOk();
});

it('sends a page visit to the confirm page and back', function (): void {
    $this->actingAs(User::factory()->create());

    $this->get('/_test/fresh')->assertRedirect(route('keyring.confirm.challenge'));
    $this->get(route('keyring.confirm.challenge'))->assertOk()->assertInertia(fn (Assert $page) => $page
        ->component('auth/confirm')->where('purpose', 'confirm')->where('factor', 'password'));
    $this->post(route('keyring.confirm.verify', 'password'), ['password' => 'password'])->assertRedirect(url('/_test/fresh'));
});
