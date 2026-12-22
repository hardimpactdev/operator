<?php

declare(strict_types=1);

namespace App\Console\Commands;

use App\Models\Device;
use App\Models\DeviceAuthorization;
use App\Models\DevicePairing;
use Illuminate\Console\Attributes\Description;
use Illuminate\Console\Attributes\Signature;
use Illuminate\Console\Command;

/** Daily: signs out devices unused for Device::IDLE_DAYS and drops finished sign-in requests. */
#[Signature('devices:prune')]
#[Description('Sign out idle devices and remove old sign-in requests')]
class PruneDevices extends Command
{
    public function handle(): int
    {
        $idle = Device::idle()->get();
        $idle->each(fn (Device $device) => $device->signOut());
        $cutoff = now()->subDay();
        $requests = DeviceAuthorization::where('expires_at', '<', $cutoff)->toBase()->delete();
        $pairings = DevicePairing::where('expires_at', '<', $cutoff)->toBase()->delete();
        $this->line("Signed out {$idle->count()} idle devices. Removed {$requests} old sign-in requests and {$pairings} old pairings.");

        return self::SUCCESS;
    }
}
