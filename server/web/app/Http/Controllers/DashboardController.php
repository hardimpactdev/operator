<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Http\Controllers\Settings\TeamController as TeamSettings;
use App\Models\Device;
use App\Models\Transcript;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

class DashboardController extends Controller
{
    /** Personal Operator activity alongside the current team's summary. */
    public function show(Request $request): Response
    {
        $user = TeamSettings::user($request);
        $team = TeamSettings::team($user);

        $transcripts = Transcript::where('user_id', $user->id);

        $response = inertia('Overview', [
            'team' => [
                'name' => $team->name,
                'isPersonal' => $team->is_personal,
                'members' => $team->memberships()->count(),
                'pendingInvitations' => $team->invitations()->whereNull('accepted_at')->where('expires_at', '>', now())->count(),
                'role' => $user->teamRole($team)?->label(),
            ],
            'stats' => [
                'devices' => $user->pairedDevices()->count(),
                'transcripts' => (clone $transcripts)->count(),
            ],
            'transcripts' => $transcripts
                ->select(['id', 'preview', 'device_name', 'platform', 'application', 'language',
                    'audio_seconds', 'transcription_seconds', 'word_count', 'recorded_at'])
                ->orderByDesc('recorded_at')->orderByDesc('id')->limit(10)->get()
                ->map(fn (Transcript $transcript): array => $transcript->summary())->values(),
            'devices' => $user->pairedDevices()->with('team')
                ->orderByDesc('last_used_at')->orderByDesc('id')->limit(10)->get()
                ->map(fn (Device $device): array => $device->toSummary())->values(),
            'now' => time(),
        ])->toResponse($request);
        $response->headers->set('Cache-Control', 'no-store');
        $response->headers->set('Referrer-Policy', 'no-referrer');

        return $response;
    }
}
