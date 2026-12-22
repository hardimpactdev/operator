<?php

declare(strict_types=1);

use App\Actions\StoreTranscript;
use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\Transcript;
use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;

function transcriptDevice(User $user): Device
{
    $team = app(CreateTeam::class)->handle($user, 'Transcript team');

    return Device::create(['user_id' => $user->id, 'team_id' => $team->id,
        'device_key' => 'transcript-device', 'name' => 'MacBook', 'platform' => 'mac']);
}

/** @return array<string, mixed> */
function transcriptData(string $id = 'recording-1'): array
{
    return ['source_id' => $id, 'text' => "Hello world.\nSecond paragraph.",
        'created_at' => '2026-10-07T10:00:00Z', 'application' => 'Safari',
        'language' => 'en', 'audio_seconds' => 12.4, 'transcription_seconds' => 0.32];
}

it('requires login for transcript pages', function () {
    $this->get('/transcripts')->assertRedirect('/login');
    $this->get('/transcripts/1')->assertRedirect('/login');
});

it('lists only your transcripts and shows full text and statistics', function () {
    $user = User::factory()->create();
    $transcript = app(StoreTranscript::class)->handle(transcriptDevice($user), transcriptData());
    app(StoreTranscript::class)->handle(transcriptDevice(User::factory()->create()), transcriptData());
    $this->actingAs($user)->get('/transcripts')->assertOk()->assertHeader('Cache-Control', 'no-store, private')
        ->assertInertia(fn (Assert $page) => $page->component('transcripts/Index')->has('transcripts.data', 1)
            ->where('transcripts.data.0.device', 'MacBook')->where('transcripts.data.0.application', 'Safari')
            ->missing('transcripts.data.0.text'));
    $this->get('/transcripts/'.$transcript->id)->assertOk()
        ->assertInertia(fn (Assert $page) => $page->component('transcripts/Show')
            ->where('transcript.text', "Hello world.\nSecond paragraph.")
            ->where('transcript.words', 4)->where('transcript.transcriptionSeconds', 0.32));
});

it('hides another users transcript even from an operator', function () {
    $transcript = app(StoreTranscript::class)->handle(transcriptDevice(User::factory()->create()), transcriptData());
    $this->actingAs(User::factory()->create(['is_operator' => true]))->get('/transcripts/'.$transcript->id)->assertNotFound();
});

it('paginates newest first and keeps signed-out device history', function () {
    $user = User::factory()->create();
    $device = transcriptDevice($user);
    for ($i = 0; $i < 26; $i++) {
        app(StoreTranscript::class)->handle($device, transcriptData('recording-'.$i));
    }
    $device->delete();
    $this->actingAs($user)->get('/transcripts')->assertInertia(fn (Assert $page) => $page
        ->has('transcripts.data', 25)->where('transcripts.total', 26)->where('transcripts.last_page', 2)
        ->where('transcripts.data.0.id', Transcript::max('id')));
    $this->get('/transcripts?page=2')->assertInertia(fn (Assert $page) => $page->has('transcripts.data', 1));
});

it('authenticates devices and derives ownership from the token', function () {
    $user = User::factory()->create();
    $device = transcriptDevice($user);
    $token = $device->issueToken();
    $data = [...transcriptData(), 'user_id' => 999, 'device_id' => 999];
    $this->postJson('/api/devices/transcripts', $data)->assertUnauthorized();
    $headers = ['Authorization' => 'Bearer '.$token];
    $this->postJson('/api/devices/transcripts', $data, $headers)->assertOk();
    $this->postJson('/api/devices/transcripts', [...$data, 'text' => 'Edited transcript'], $headers)->assertOk();
    expect(Transcript::count())->toBe(1);
    $transcript = Transcript::firstOrFail();
    expect($transcript->user_id)->toBe($user->id)->and($transcript->device_id)->toBe($device->id)
        ->and($transcript->text)->toBe('Edited transcript');
    $device->delete();
    $this->postJson('/api/devices/transcripts', $data, $headers)->assertUnauthorized();
});

it('validates data and authenticates idempotent engine ingestion', function () {
    config(['operator.engine.admin_token' => 'engine-secret']);
    $device = transcriptDevice(User::factory()->create());
    $data = [...transcriptData(), 'device_id' => $device->id];
    $this->postJson('/internal/transcripts', $data)->assertUnauthorized();
    $headers = ['Authorization' => 'Bearer engine-secret'];
    $this->postJson('/internal/transcripts', [...$data, 'audio_seconds' => -1], $headers)->assertUnprocessable();
    $this->postJson('/internal/transcripts', [...$data, 'text' => ''], $headers)->assertUnprocessable();
    $this->postJson('/internal/transcripts', $data, $headers)->assertOk();
    $this->postJson('/internal/transcripts', $data, $headers)->assertOk();
    expect(Transcript::count())->toBe(1);
});
