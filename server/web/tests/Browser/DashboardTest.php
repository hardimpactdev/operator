<?php

use App\Actions\StoreTranscript;
use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;

it('shows useful empty states on the overview', function () {
    $this->actingAs(User::factory()->create());
    visit('/dashboard')->assertSee('No transcripts yet')->assertSee('No devices signed in')
        ->assertSee('Members')->assertSee('Your role')->assertNoJavaScriptErrors();
});

it('opens recent transcripts and the full device list from the overview', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'Personal');
    $device = Device::create(['user_id' => $user->id, 'team_id' => $team->id,
        'name' => 'Dashboard Mac', 'platform' => 'mac', 'device_key' => 'dashboard-browser',
        'last_used_at' => now(), 'dictations' => 3, 'audio_seconds' => 120]);
    $transcript = app(StoreTranscript::class)->handle($device,
        ['source_id' => 'dashboard-browser', 'text' => 'A transcript from the dashboard.', 'audio_seconds' => 12, 'created_at' => now()->toISOString()]);
    $this->actingAs($user);

    visit('/dashboard')->assertSee('Latest transcripts')->assertSee('Dashboard Mac')
        ->assertSee('12 s')->assertSee('2 min')
        ->click('[data-test="transcript-'.$transcript->id.'"]')
        ->assertPathIs('/transcripts/'.$transcript->id)
        ->assertSee('A transcript from the dashboard.')->assertNoJavaScriptErrors();
    visit('/dashboard')->click('[data-test="view-all-devices"]')->assertPathIs('/devices')
        ->assertSee('Dashboard Mac')->assertNoJavaScriptErrors();
    visit('/dashboard')->click('[data-test="view-all-latest-transcripts"]')->assertPathIs('/transcripts')
        ->assertSee('A transcript from the dashboard.')->assertNoJavaScriptErrors();
});
