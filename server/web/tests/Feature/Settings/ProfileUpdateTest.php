<?php

declare(strict_types=1);

use App\Models\User;
use Illuminate\Support\Facades\Notification;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Changes\EmailChanges;
use Keyring\Exceptions\ProtectedAttributeException;
use Keyring\Models\Authenticator;

it('saves the name', function (): void {
    $user = User::factory()->create();

    $this->actingAs($user)->patch('/settings/profile', ['name' => 'Test User'])->assertSessionHasNoErrors()->assertRedirect('/settings/profile');

    expect($user->fresh())->name->toBe('Test User')->email_verified_at->not->toBeNull();
});

it('refuses to write the email address directly', function (): void {
    $user = User::factory()->create(['name' => 'Before', 'email' => 'before@example.com']);

    $this->actingAs($user)->patch('/settings/profile', ['name' => 'After', 'email' => 'after@example.com'])->assertSessionHasErrors('email');
    expect($user->fresh())->name->toBe('Before')->email->toBe('before@example.com');

    expect(fn () => $user->update(['email' => 'after@example.com']))->toThrow(ProtectedAttributeException::class);
});

it('keeps a new email address pending until it is confirmed, and can cancel it', function (): void {
    Notification::fake();
    $user = User::factory()->create(['email' => 'old@example.com']);
    $pending = fn () => app(EmailChanges::class)->pending($user);
    $this->actingAs($user);

    $this->postJson('/user/email', ['email' => 'new@example.com'])->assertStatus(423);
    expect($pending())->toBeNull();

    $this->freshAt(now())->postJson('/user/email', ['email' => 'new@example.com'])->assertOk()->assertJson(['status' => 'email-change-requested']);
    expect($user->fresh()->email)->toBe('old@example.com');
    $this->get('/settings/profile')->assertInertia(fn (Assert $page) => $page
        ->component('settings/profile')->where('pendingEmail.email', 'new@example.com')->where('pendingEmail.confirmed', false));

    $this->freshAt(now()->subHour())->deleteJson('/user/email')->assertStatus(423);
    expect($pending())->not->toBeNull();
    $this->freshAt(now())->deleteJson('/user/email')->assertOk()->assertJson(['status' => 'email-change-cancelled']);
    expect($pending())->toBeNull()->and($user->fresh()->email)->toBe('old@example.com');
    $this->get('/settings/profile')->assertInertia(fn (Assert $page) => $page->where('pendingEmail', null));
});

it('deletes the account only after a confirmation', function (): void {
    $user = User::factory()->create();
    Authenticator::factory()->emailCode()->for($user, 'authenticatable')->unconfirmed()->create();

    $this->actingAs($user)->deleteJson('/settings/profile')->assertStatus(423);
    $this->assertModelExists($user);

    $this->postJson(route('keyring.confirm.verify', 'password'), ['password' => 'password'])->assertOk();
    $this->deleteJson('/settings/profile')->assertOk()->assertJson(['redirect' => url('/')]);
    $this->assertGuest();
    $this->assertModelMissing($user);
    $this->assertDatabaseEmpty('keyring_authenticators');
});
