<?php

declare(strict_types=1);

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    public function up(): void
    {
        Schema::create('transcripts', function (Blueprint $table): void {
            $table->id();
            $table->foreignId('user_id')->constrained()->cascadeOnDelete();
            $table->foreignId('device_id')->constrained()->cascadeOnDelete();
            $table->string('source_id', 128);
            $table->text('text');
            $table->string('preview', 200);
            $table->string('device_name');
            $table->string('platform', 16);
            $table->string('application')->nullable();
            $table->string('application_id')->nullable();
            $table->string('language', 32)->nullable();
            $table->double('audio_seconds')->nullable();
            $table->double('transcription_seconds')->nullable();
            $table->unsignedInteger('word_count');
            $table->timestamp('recorded_at');
            $table->timestamps();
            $table->unique(['device_id', 'source_id']);
            $table->index(['user_id', 'recorded_at', 'id']);
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('transcripts');
    }
};
