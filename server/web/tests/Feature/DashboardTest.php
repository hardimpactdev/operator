<?php

use App\Actions\StoreTranscript;
use App\Actions\Teams\CreateTeam;
use App\Models\Device;
use App\Models\User;
use Inertia\Testing\AssertableInertia as Assert;

it('shows empty activity for a new account', function () {
    $this->actingAs(User::factory()->create())->get('/dashboard')->assertSuccessful()
        ->assertHeader('Cache-Control', 'no-store, private')
        ->assertHeader('Referrer-Policy', 'no-referrer')
        ->assertInertia(fn (Assert $page) => $page->component('Overview')->missing('navigation')
            ->where('stats.devices', 0)->where('stats.transcripts', 0)
            ->has('devices', 0)->has('transcripts', 0)->where('team.members', 1));
});

it('counts all your activity but limits each preview to ten newest records', function () {
    $user = User::factory()->create();
    $team = app(CreateTeam::class)->handle($user, 'My team');
    for ($i = 0; $i < 12; $i++) {
        $device = Device::create(['user_id' => $user->id, 'team_id' => $team->id,
            'device_key' => 'dashboard-'.$i, 'name' => 'Mac '.$i, 'platform' => 'mac',
            'token_hash' => 'secret-'.$i, 'last_used_at' => now()->addSeconds($i)]);
        app(StoreTranscript::class)->handle($device, ['source_id' => 'recording-'.$i,
            'text' => 'Recording '.$i, 'created_at' => now()->addMinutes($i)->toISOString()]);
    }
    $device->delete(); // History remains, signed-out device is excluded.
    $other = User::factory()->create();
    $foreign = Device::create(['user_id' => $other->id, 'team_id' => $team->id,
        'device_key' => 'foreign', 'name' => 'Other user Mac', 'platform' => 'mac']);
    app(StoreTranscript::class)->handle($foreign, ['source_id' => 'foreign', 'text' => 'Other user transcript', 'created_at' => now()->toISOString()]);

    $this->actingAs($user)->get('/dashboard')->assertSuccessful()
        ->assertInertia(fn (Assert $page) => $page->component('Overview')
            ->where('stats.devices', 11)->where('stats.transcripts', 12)
            ->has('devices', 10)->where('devices.0.name', 'Mac 10')->where('devices.9.name', 'Mac 1')
            ->missing('devices.0.token_hash')->missing('devices.0.device_key')
            ->has('transcripts', 10)->where('transcripts.0.preview', 'Recording 11')
            ->where('transcripts.9.preview', 'Recording 2')->missing('transcripts.0.text'));
});
