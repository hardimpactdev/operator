<?php

use App\Models\User;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Http;
use Tests\Feature\EngineFakes;

beforeEach(function () {
    config(['operator.engine.admin_url' => 'http://engine.test', 'operator.engine.admin_token' => 'admin-secret',
        'operator.addresses.operator' => '192.0.2.7:12330', 'operator.addresses.openai' => 'http://192.0.2.7:12331']);
    $this->actingAs(User::factory()->operator()->create());
});

it('redirects the removed clients page to the server', function () {
    Http::fake();
    $this->get('/clients')->assertRedirect('/server');
    Http::assertNothingSent();
});

it('adds a client and flashes its token once', function () {
    Http::fake(['engine.test/admin/clients' => Http::response(['client' => EngineFakes::client('c2', "Nick's iPhone", 'diction', false), 'token' => str_repeat('a', 64)], 201)]);

    $this->from('/clients')
        ->post('/clients', ['name' => "Nick's iPhone", 'kind' => 'diction'])
        ->assertRedirect('/clients')
        ->assertSessionHas('newToken', fn (array $flash) => $flash['token'] === str_repeat('a', 64) && $flash['rotated'] === false);

    Http::assertSent(fn (Request $request) => $request->method() === 'POST' && $request['name'] === "Nick's iPhone" && $request['kind'] === 'diction');
});

it('validates a new client', function () {
    Http::fake();

    $this->from('/clients')->post('/clients', ['name' => '', 'kind' => 'phone'])
        ->assertSessionHasErrors(['name', 'kind']);

    Http::assertNothingSent();
});

it('renames, rotates, revokes and deletes through the engine', function () {
    Http::fake([
        'engine.test/admin/clients/c1/rotate' => Http::response(['client' => EngineFakes::client(), 'token' => str_repeat('b', 64)]),
        'engine.test/admin/clients/c1/revoke' => Http::response(['client' => EngineFakes::client()]),
        'engine.test/admin/clients/c1' => Http::sequence()
            ->push(['client' => EngineFakes::client(name: 'MacBook')])
            ->push(null, 204),
    ]);

    $this->from('/clients')->patch('/clients/c1', ['name' => 'MacBook', 'kind' => 'operator'])->assertSessionHas('toast');
    $this->from('/clients')->post('/clients/c1/rotate')->assertSessionHas('newToken', fn (array $flash) => $flash['rotated'] === true);
    $this->from('/clients')->post('/clients/c1/revoke')->assertSessionHas('toast');
    $this->from('/clients')->delete('/clients/c1')->assertSessionHas('toast');

    Http::assertSentCount(4);
});

it('reports what the engine refuses', function () {
    Http::fake(['engine.test/admin/clients/c9/revoke' => Http::response(['error' => ['message' => 'no such client']], 404)]);

    $this->from('/clients')->post('/clients/c9/revoke')
        ->assertRedirect('/clients')
        ->assertSessionHasErrors(['engine' => 'no such client']);
});

it('keeps guests out', function () {
    auth()->logout();

    $this->get('/clients')->assertRedirect('/login');
    $this->post('/clients', ['name' => 'x', 'kind' => 'operator'])->assertRedirect('/login');
});
