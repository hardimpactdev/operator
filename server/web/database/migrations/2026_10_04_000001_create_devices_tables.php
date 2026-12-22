<?php

declare(strict_types=1);

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/**
 * Devices: an app on a device where a user is signed in, for one team (docs/platform.md). Signing
 * out soft-deletes; signing in again with the same user, team and device key restores the record.
 * Device authorizations are the sign-in requests (the device-code flow).
 */
return new class extends Migration
{
    public function up(): void
    {
        Schema::create('devices', function (Blueprint $table): void {
            $table->id();
            $table->foreignId('user_id')->constrained()->cascadeOnDelete();
            $table->foreignId('team_id')->constrained()->cascadeOnDelete();
            $table->string('name');
            $table->string('platform', 16);
            $table->string('device_key', 128);
            $table->string('token_hash', 64)->nullable()->unique();
            $table->unsignedInteger('dictations')->default(0);
            $table->double('audio_seconds')->default(0);
            $table->timestamp('last_used_at')->nullable();
            $table->timestamps();
            $table->softDeletes();
            $table->index(['user_id', 'team_id', 'device_key']);
        });

        Schema::create('device_authorizations', function (Blueprint $table): void {
            $table->id();
            $table->string('device_code_hash', 64)->unique();
            $table->string('user_code', 9)->unique();
            $table->string('name');
            $table->string('platform', 16);
            $table->string('device_key', 128);
            $table->foreignId('user_id')->nullable()->constrained()->cascadeOnDelete();
            $table->foreignId('device_id')->nullable()->constrained()->nullOnDelete();
            $table->timestamp('approved_at')->nullable();
            $table->timestamp('denied_at')->nullable();
            $table->timestamp('consumed_at')->nullable();
            $table->timestamp('expires_at');
            $table->timestamps();
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('device_authorizations');
        Schema::dropIfExists('devices');
    }
};
