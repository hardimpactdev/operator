<?php

declare(strict_types=1);

namespace Tests\Feature\Settings;

use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Collection;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Cookie;
use Illuminate\Testing\TestResponse;
use Tests\TestCase;

/**
 * The security page lists sessions and devices from Keyring's own routes, and
 * ends them there. Each browser here signs in for real and keeps its cookies.
 */
class AccountAccessTest extends TestCase
{
    use RefreshDatabase;

    private const string LAPTOP = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';

    private const string PHONE = 'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0';

    private ?string $browser = null;

    /** @var array<string, string> */
    private array $userAgents = [];

    /** @var array<string, array<string, string>> */
    private array $cookies = [];

    protected function setUp(): void
    {
        parent::setUp();

        config(['inertia.ssr.enabled' => false]);
        $this->withoutVite();
    }

    public function test_sessions_are_listed_with_the_current_one_marked(): void
    {
        $this->signInOnBoth(User::factory()->create());

        foreach (['laptop' => 'Safari on macOS', 'phone' => 'Firefox on Linux'] as $browser => $name) {
            $sessions = $this->listed($browser, 'sessions');

            $this->assertCount(2, $sessions);
            $this->assertSame([$name], $sessions->where('current', true)->pluck('name')->all());
        }
    }

    public function test_one_session_can_be_ended(): void
    {
        $this->signInOnBoth(User::factory()->create());
        $phone = $this->listed('laptop', 'sessions')->firstWhere('current', false);

        $this->on('laptop')->deleteJson(route('keyring.sessions.destroy', $phone['id']))
            ->assertOk()
            ->assertJson(['status' => 'session-revoked']);

        $this->assertSame([true], $this->listed('laptop', 'sessions')->pluck('current')->all());
        $this->assertSignedOut('phone');
    }

    public function test_ending_all_other_sessions_keeps_the_current_one(): void
    {
        $user = User::factory()->create();
        $this->signInOnBoth($user);
        $this->signIn('tablet', $user, self::PHONE);

        $this->on('laptop')->deleteJson(route('keyring.sessions.destroy-others'))
            ->assertOk()
            ->assertJson(['status' => 'sessions-revoked']);

        $this->assertSame([true], $this->listed('laptop', 'sessions')->pluck('current')->all());
        $this->on('laptop')->get('/settings/security')->assertOk();
        $this->assertSignedOut('phone');
        $this->assertSignedOut('tablet');
    }

    public function test_ending_the_current_session_signs_out(): void
    {
        $this->signInOnBoth(User::factory()->create());
        $current = $this->listed('laptop', 'sessions')->firstWhere('current', true);

        $this->on('laptop')->deleteJson(route('keyring.sessions.destroy', $current['id']))->assertNoContent();

        $this->assertSignedOut('laptop');
        $this->assertSame([true], $this->listed('phone', 'sessions')->pluck('current')->all());
    }

    public function test_devices_are_listed_with_the_current_one_marked(): void
    {
        $this->signInOnBoth(User::factory()->create());

        $devices = $this->listed('laptop', 'devices');

        $this->assertCount(2, $devices);
        $this->assertSame(['Safari on macOS'], $devices->where('current', true)->pluck('description')->all());
        $this->assertSame([1, 1], $devices->pluck('sessions')->all());
        $this->assertSame([false, false], $devices->pluck('trusted')->all());
    }

    public function test_forgetting_a_device_ends_its_sessions(): void
    {
        $this->signInOnBoth(User::factory()->create());
        $phone = $this->listed('laptop', 'devices')->firstWhere('current', false);

        $this->on('laptop')->deleteJson(route('keyring.devices.destroy', $phone['id']))
            ->assertOk()
            ->assertJson(['status' => 'device-revoked'])
            ->assertJsonMissingPath('redirect');

        $this->assertSame([true], $this->listed('laptop', 'devices')->pluck('current')->all());
        $this->assertSame([true], $this->listed('laptop', 'sessions')->pluck('current')->all());
        $this->assertSignedOut('phone');
    }

    public function test_forgetting_the_current_device_signs_out(): void
    {
        $this->signInOnBoth(User::factory()->create());
        $current = $this->listed('laptop', 'devices')->firstWhere('current', true);

        $this->on('laptop')->deleteJson(route('keyring.devices.destroy', $current['id']))
            ->assertOk()
            ->assertJson(['status' => 'device-revoked', 'page' => 'login', 'redirect' => route('login')]);

        $this->assertSignedOut('laptop');
        $this->assertSame([true], $this->listed('phone', 'sessions')->pluck('current')->all());
    }

    public function test_users_only_see_and_end_their_own_access(): void
    {
        $this->signIn('laptop', User::factory()->create(), self::LAPTOP);
        $this->signIn('phone', User::factory()->create(), self::PHONE);
        $session = $this->listed('phone', 'sessions')->sole();
        $device = $this->listed('phone', 'devices')->sole();

        $this->assertNotContains($session['id'], $this->listed('laptop', 'sessions')->pluck('id'));
        $this->assertNotContains($device['id'], $this->listed('laptop', 'devices')->pluck('id'));

        $this->on('laptop')->deleteJson(route('keyring.sessions.destroy', $session['id']))->assertNotFound();
        $this->on('laptop')->deleteJson(route('keyring.devices.destroy', $device['id']))->assertNotFound();
        $this->on('laptop')->deleteJson(route('keyring.sessions.destroy-others'))->assertOk();

        $this->assertSame([$session['id']], $this->listed('phone', 'sessions')->pluck('id')->all());
        $this->assertSame([$device['id']], $this->listed('phone', 'devices')->pluck('id')->all());
    }

    public function test_a_stale_session_has_to_confirm_before_it_ends_access(): void
    {
        $this->signInOnBoth(User::factory()->create());
        $phone = $this->listed('laptop', 'sessions')->firstWhere('current', false);
        $device = $this->listed('laptop', 'devices')->firstWhere('current', false);
        $urls = [
            route('keyring.sessions.destroy', $phone['id']),
            route('keyring.sessions.destroy-others'),
            route('keyring.devices.destroy', $device['id']),
        ];

        $this->travel(16)->minutes();

        foreach ($urls as $url) {
            $this->on('laptop')->deleteJson($url)->assertStatus(423)->assertJson(['page' => 'confirm']);
        }

        $this->assertCount(2, $this->listed('laptop', 'sessions'));
        $this->assertCount(2, $this->listed('laptop', 'devices'));

        $this->on('laptop')->postJson(route('keyring.confirm.verify', 'password'), ['password' => 'password'])->assertOk();
        $this->on('laptop')->deleteJson($urls[0])->assertOk();
        $this->assertSignedOut('phone');
    }

    public function test_guests_can_not_read_the_lists(): void
    {
        $this->getJson(route('keyring.sessions.index'))->assertUnauthorized();
        $this->getJson(route('keyring.devices.index'))->assertUnauthorized();
    }

    private function signInOnBoth(User $user): void
    {
        $this->signIn('laptop', $user, self::LAPTOP);
        $this->signIn('phone', $user, self::PHONE);
    }

    private function signIn(string $browser, User $user, string $userAgent): void
    {
        $this->userAgents[$browser] = $userAgent;

        $this->on($browser)->postJson('/login', ['email' => $user->email, 'password' => 'password'])->assertOk();
    }

    /**
     * Send the next request from this browser, with nothing left in memory
     * from the one before it.
     */
    private function on(string $browser): static
    {
        $this->browser = $browser;
        $this->unencryptedCookies = $this->cookies[$browser] ?? [];

        Auth::forgetGuards();
        Cookie::flushQueuedCookies();
        session()->flush();
        $this->app->forgetScopedInstances();

        return $this->withCredentials()->withHeader('User-Agent', $this->userAgents[$browser]);
    }

    /**
     * @return Collection<int, array<string, mixed>>
     */
    private function listed(string $browser, string $list): Collection
    {
        return collect($this->on($browser)->getJson(route("keyring.{$list}.index"))->assertOk()->json($list));
    }

    private function assertSignedOut(string $browser): void
    {
        $this->on($browser)->getJson(route('keyring.sessions.index'))->assertUnauthorized();
    }

    /**
     * Keep the cookies a response sets, as the browser would.
     */
    protected function createTestResponse($response, $request): TestResponse
    {
        if ($this->browser !== null) {
            foreach ($response->headers->getCookies() as $cookie) {
                if ($cookie->isCleared()) {
                    unset($this->cookies[$this->browser][$cookie->getName()]);
                } else {
                    $this->cookies[$this->browser][$cookie->getName()] = (string) $cookie->getValue();
                }
            }
        }

        return parent::createTestResponse($response, $request);
    }
}
