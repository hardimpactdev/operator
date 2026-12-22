<?php

use App\Actions\StoreTranscript;
use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;

it('opens a transcript from the menu and returns to the overview', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'Browser team');
    $device = Device::create(['user_id' => $user->id, 'team_id' => $team->id,
        'device_key' => 'transcript-browser', 'name' => 'Test MacBook', 'platform' => 'mac']);
    $transcript = app(StoreTranscript::class)->handle($device, [
        'source_id' => 'browser-recording', 'text' => "A transcript from Safari.\nAnother paragraph.",
        'created_at' => '2026-10-07T10:00:00Z', 'application' => 'Safari',
        'audio_seconds' => 12.4, 'transcription_seconds' => 0.32, 'language' => 'en',
    ]);
    $this->actingAs($user);
    visit('/devices')->click('Transcripts')->assertSee('Test MacBook')->assertSee('Safari')
        ->click('[data-test="transcript-'.$transcript->id.'"]')
        ->assertSee('Another paragraph.')->assertSee('Transcription time')->assertSee('0.32 s')
        ->assertNoJavaScriptErrors()->click('All transcripts')->assertSee('Your transcripts from Operator');
});

it('shows an empty transcript history', function () {
    $user = User::factory()->create();
    app(CreateTeam::class)->handle($user, 'Empty team');
    $this->actingAs($user);
    visit('/transcripts')->assertSee('No transcripts yet')->assertNoJavaScriptErrors();
});
