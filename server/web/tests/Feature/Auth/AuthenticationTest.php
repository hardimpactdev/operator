<?php

declare(strict_types=1);

use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;
use Keyring\Models\Authenticator;
use Keyring\Testing\VirtualAuthenticator;

const RECOVERY_CODE = 'aaaa-bbbb-cccc-dddd-eeee-ffff-gg';

function userWithApp(): User
{
    $user = User::factory()->create();
    Authenticator::factory()->totp('JBSWY3DPEHPK3PXP')->established()->for($user, 'authenticatable')->create();
    Authenticator::factory()->recoveryCodes([RECOVERY_CODE])->established()->for($user, 'authenticatable')->create();

    return $user;
}

it('renders the login page', function (): void {
    $this->get('/login')->assertOk()->assertInertia(fn (Assert $page) => $page
        ->component('auth/login')->where('canResetPassword', true)->where('canRegister', true));
});

it('signs in with a password and carries on to the page that was asked for', function (): void {
    $user = User::factory()->create();

    $this->get('/device?code=ABCD-1234')->assertRedirect(route('login'));
    $this->post('/login', ['email' => strtoupper($user->email), 'password' => 'password'])->assertRedirect(url('/device?code=ABCD-1234'));

    $this->assertAuthenticatedAs($user);
});

it('refuses a wrong password and an unknown account in the same way', function (): void {
    foreach ([User::factory()->create()->email, 'nobody@example.com'] as $email) {
        $this->post('/login', ['email' => $email, 'password' => 'wrong-password'])->assertRedirect();
        expect($this->sessionErrors()->first('email'))->toBe(__('auth.failed'));
        $this->assertGuest();
    }
});

it('asks for the authenticator app after the password', function (): void {
    $user = userWithApp();

    $this->post('/login', ['email' => $user->email, 'password' => 'password'])->assertRedirect(route('keyring.login.challenge'));
    $this->assertGuest();
    $this->get(route('keyring.login.challenge'))->assertOk()->assertInertia(fn (Assert $page) => $page
        ->component('auth/challenge')->where('factor', 'totp')->where('purpose', 'login'));

    $this->post(route('keyring.login.verify', 'totp'), ['code' => '000000'])->assertSessionHasErrors('code');
    $this->assertGuest();

    $this->post(route('keyring.login.verify', 'totp'), ['code' => $this->totpCode('JBSWY3DPEHPK3PXP')])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($user);
});

it('takes a recovery code once', function (): void {
    $user = userWithApp();

    $this->post('/login', ['email' => $user->email, 'password' => 'password']);
    $this->post(route('keyring.login.verify', 'recovery'), ['code' => RECOVERY_CODE])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($user);
    $this->post('/logout');

    $this->post('/login', ['email' => $user->email, 'password' => 'password']);
    $this->post(route('keyring.login.verify', 'recovery'), ['code' => RECOVERY_CODE])->assertSessionHasErrors('code');
    $this->assertGuest();
});

it('signs in with a passkey, and not with somebody else\'s signature', function (): void {
    $user = User::factory()->create();
    $key = new VirtualAuthenticator;
    $this->actingAs($user)->freshAt(now());
    $options = $this->postJson(route('keyring.authenticators.store', 'passkey'), ['password' => 'password'])->json('enrollment.options');
    $this->postJson(route('keyring.authenticators.confirm', 'passkey'), ['credential' => $key->register($options)])->assertOk();
    $this->post('/logout');

    $options = $this->getJson(route('keyring.login.options', 'passkey'))->json('options');
    $this->postJson(route('keyring.login.factor', 'passkey'), ['credential' => (new VirtualAuthenticator)->assert($options)])->assertUnprocessable();
    $this->assertGuest();

    $options = $this->getJson(route('keyring.login.options', 'passkey'))->json('options');
    $this->post(route('keyring.login.factor', 'passkey'), ['credential' => $key->assert($options)])->assertRedirect('/dashboard');
    $this->assertAuthenticatedAs($user);
});

it('signs out', function (): void {
    $this->actingAs(User::factory()->create())->post('/logout')->assertRedirect('/');

    $this->assertGuest();
});
