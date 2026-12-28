<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Support\Facades\Hash;

const NEW_PASSWORD = 'seven purple kettles hum';

/** @return array<string, string> */
function passwordForm(string $current = 'password'): array
{
    return ['current_password' => $current, 'password' => NEW_PASSWORD, 'password_confirmation' => NEW_PASSWORD];
}

it('has the password form on the security page', function (): void {
    $this->actingAs(User::factory()->create())->get('/settings/password')->assertRedirect('/settings/security');
});

it('changes the password', function (): void {
    $user = User::factory()->create();

    $this->actingAs($user)->freshAt(now())->putJson('/user/password', passwordForm())->assertOk()->assertJson(['status' => 'password-updated']);

    expect(Hash::check(NEW_PASSWORD, $user->fresh()->password))->toBeTrue();
    $this->assertAuthenticated();
});

it('changes nothing without a confirmation or with the wrong password', function (): void {
    $user = User::factory()->create();

    $this->actingAs($user)->putJson('/user/password', passwordForm())->assertStatus(423);
    $this->freshAt(now())->putJson('/user/password', passwordForm('wrong-password'))->assertJsonValidationErrors('current_password');

    expect(Hash::check('password', $user->fresh()->password))->toBeTrue();
});
