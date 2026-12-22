<?php

declare(strict_types=1);

use App\Http\Controllers\Api\DeviceSignInController;
use App\Http\Controllers\Api\DeviceTranscriptController;
use App\Http\Controllers\ClientsController;
use App\Http\Controllers\DashboardController;
use App\Http\Controllers\DeviceApprovalController;
use App\Http\Controllers\DevicePairingController;
use App\Http\Controllers\DevicesController;
use App\Http\Controllers\HomeController;
use App\Http\Controllers\Internal\EngineDevicesController;
use App\Http\Controllers\Internal\EngineTranscriptController;
use App\Http\Controllers\InvitationController;
use App\Http\Controllers\ServerController;
use App\Http\Controllers\Settings\AppearanceController;
use App\Http\Controllers\Settings\PasswordController;
use App\Http\Controllers\Settings\ProfileController;
use App\Http\Controllers\Settings\SecurityController;
use App\Http\Controllers\Settings\TeamController as SettingsTeamController;
use App\Http\Controllers\Settings\TwoFactorAuthenticationController;
use App\Http\Controllers\Teams\TeamController;
use App\Http\Controllers\Teams\TeamInvitationController;
use App\Http\Controllers\Teams\TeamMemberController;
use App\Http\Controllers\TranscriptsController;
use App\Http\Middleware\AuthenticateEngine;
use Illuminate\Support\Facades\Route;

Route::get('/', [HomeController::class, 'show'])->name('home');
Route::get('pair', [DevicePairingController::class, 'landing'])->name('pair');

Route::middleware('auth')->group(function (): void {
    Route::get('transcripts', [TranscriptsController::class, 'index'])->name('transcripts.index');
    Route::get('transcripts/{transcript}', [TranscriptsController::class, 'show'])->name('transcripts.show');

    Route::get('dashboard', [DashboardController::class, 'show'])->name('dashboard');

    Route::prefix('device')->middleware('throttle:20,1')->name('device.')->group(function (): void {
        Route::get('', [DeviceApprovalController::class, 'show'])->name('show');
        Route::post('{code}/approve', [DeviceApprovalController::class, 'approve'])->name('approve');
        Route::post('{code}/deny', [DeviceApprovalController::class, 'deny'])->name('deny');
    });

    Route::prefix('devices')->name('devices.')->group(function (): void {
        Route::get('', [DevicesController::class, 'index'])->name('index');
        Route::post('pairings', [DevicePairingController::class, 'store'])->name('pairings.store')->middleware('throttle:20,1');
        Route::get('pairings/{pairing}', [DevicePairingController::class, 'show'])->name('pairings.show');
        Route::delete('{device}', [DevicesController::class, 'destroy'])->name('destroy');
    });

    Route::prefix('teams')->name('teams.')->group(function (): void {
        Route::post('', [TeamController::class, 'store'])->name('store');
        Route::put('{team}/current', [TeamController::class, 'switch'])->name('switch');
    });
});

Route::middleware(['auth', 'can:operate'])->group(function (): void {
    Route::get('server', [ServerController::class, 'show'])->name('server');
    Route::put('server/precision', [ServerController::class, 'updatePrecision'])->name('server.precision');

    Route::prefix('clients')->name('clients.')->group(function (): void {
        Route::redirect('', '/server');
        Route::post('', [ClientsController::class, 'store'])->name('store');
        Route::patch('{id}', [ClientsController::class, 'update'])->name('update');
        Route::delete('{id}', [ClientsController::class, 'destroy'])->name('destroy');
        Route::post('{id}/revoke', [ClientsController::class, 'revoke'])->name('revoke');
        Route::post('{id}/rotate', [ClientsController::class, 'rotate'])->name('rotate');
    });
});

Route::prefix('settings')->middleware('auth')->group(function (): void {
    Route::get('two-factor', [TwoFactorAuthenticationController::class, 'show'])->name('two-factor.show')->middleware('verified');

    Route::name('settings.')->group(function (): void {
        Route::get('appearance', [AppearanceController::class, 'edit'])->name('appearance.edit');

        // Devices has its own page now.
        Route::redirect('devices', '/devices');

        Route::get('password', [PasswordController::class, 'edit'])->name('password.edit');
        Route::put('password', [PasswordController::class, 'update'])->name('password.update');

        Route::get('profile', [ProfileController::class, 'edit'])->name('profile.edit');
        Route::patch('profile', [ProfileController::class, 'update'])->name('profile.update');
        Route::delete('profile', [ProfileController::class, 'destroy'])->name('profile.destroy');

        Route::get('security', [SecurityController::class, 'edit'])->name('security.edit')->middleware('verified');
        Route::put('security', [SecurityController::class, 'update'])->name('security.update');

        Route::get('team', [SettingsTeamController::class, 'edit'])->name('team.edit');
        Route::patch('team', [SettingsTeamController::class, 'update'])->name('team.update');
        Route::delete('team', [SettingsTeamController::class, 'destroy'])->name('team.destroy');
        Route::post('team/leave', [SettingsTeamController::class, 'leave'])->name('team.leave');

        Route::post('team/invitations', [TeamInvitationController::class, 'store'])->name('team.invitations.store');
        Route::delete('team/invitations/{invitation}', [TeamInvitationController::class, 'destroy'])->name('team.invitations.destroy');
        Route::post('team/invitations/{invitation}/resend', [TeamInvitationController::class, 'resend'])->name('team.invitations.resend');

        Route::patch('team/members/{member}', [TeamMemberController::class, 'update'])->name('team.members.update');
        Route::delete('team/members/{member}', [TeamMemberController::class, 'destroy'])->name('team.members.destroy');
        Route::delete('team/members/{member}/devices/{device}', [TeamMemberController::class, 'signOutDevice'])->name('team.members.devices.destroy');
    });
});

Route::prefix('invitations')->name('invitations.')->group(function (): void {
    Route::get('{invitation}', [InvitationController::class, 'show'])->name('show');
    Route::delete('{invitation}', [InvitationController::class, 'decline'])->name('decline')->middleware('auth');
    Route::post('{invitation}/accept', [InvitationController::class, 'accept'])->name('accept')->middleware('auth');
});

Route::prefix('api')->name('api.')->group(function (): void {
    Route::post('devices/transcripts', [DeviceTranscriptController::class, 'store'])->name('devices.transcripts')->middleware('throttle:120,1');
    Route::post('devices/pair', [DevicePairingController::class, 'redeem'])->name('devices.pair')->middleware('throttle:20,1');
    Route::post('devices/authorize', [DeviceSignInController::class, 'requestCode'])->name('devices.authorize')->middleware('throttle:20,1');
    Route::post('devices/token', [DeviceSignInController::class, 'token'])->name('devices.token')->middleware('throttle:120,1');
    Route::get('devices/me', [DeviceSignInController::class, 'me'])->name('devices.me');
    Route::post('devices/sign-out', [DeviceSignInController::class, 'signOut'])->name('devices.sign-out');
});

// The engine calls these with its admin token (AuthenticateEngine), never a browser.
Route::prefix('internal')->name('internal.')->middleware(AuthenticateEngine::class)->group(function (): void {
    Route::post('transcripts', [EngineTranscriptController::class, 'store'])->name('transcripts.store');
    Route::post('devices/authenticate', [EngineDevicesController::class, 'authenticate'])->name('devices.authenticate');
    Route::post('devices/usage', [EngineDevicesController::class, 'usage'])->name('devices.usage');
});

require base_path('vendor/laravel/passkeys/routes/routes.php');
