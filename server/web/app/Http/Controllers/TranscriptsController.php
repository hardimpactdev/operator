<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use App\Http\Controllers\Settings\TeamController;
use App\Models\Transcript;
use Illuminate\Http\Request;
use Inertia\Inertia;
use Symfony\Component\HttpFoundation\Response;

class TranscriptsController extends Controller
{
    public function index(Request $request): Response
    {
        $transcripts = Transcript::where('user_id', TeamController::user($request)->id)
            ->select(['id', 'preview', 'device_name', 'platform', 'application', 'language',
                'audio_seconds', 'transcription_seconds', 'word_count', 'recorded_at'])
            ->orderByDesc('recorded_at')->orderByDesc('id')->paginate(25);

        return $this->privateResponse($request, 'transcripts/Index', [
            'transcripts' => $transcripts->through(fn (Transcript $transcript): array => $transcript->summary()),
        ]);
    }

    public function show(Request $request, Transcript $transcript): Response
    {
        abort_unless($transcript->user_id === TeamController::user($request)->id, 404);

        return $this->privateResponse($request, 'transcripts/Show', [
            'transcript' => [...$transcript->summary(), 'text' => $transcript->text, 'applicationId' => $transcript->application_id],
        ]);
    }

    /** @param array<string, mixed> $props */
    private function privateResponse(Request $request, string $page, array $props): Response
    {
        $response = Inertia::render($page, $props)->toResponse($request);
        $response->headers->set('Cache-Control', 'no-store');
        $response->headers->set('Referrer-Policy', 'no-referrer');

        return $response;
    }
}
