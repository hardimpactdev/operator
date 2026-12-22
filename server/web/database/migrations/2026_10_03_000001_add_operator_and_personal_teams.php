<?php

declare(strict_types=1);

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;
use Illuminate\Support\Str;

/**
 * Operators run the platform (the engine, its GPUs, its clients). Users from before teams were
 * all operators (there was no sign-up); they get one, plus a personal team each.
 */
return new class extends Migration
{
    public function up(): void
    {
        Schema::table('users', function (Blueprint $table): void {
            $table->boolean('is_operator')->default(false)->after('password');
        });

        foreach (DB::table('users')->whereNull('current_team_id')->get() as $user) {
            $now = now();
            $teamId = DB::table('teams')->insertGetId([
                'name' => $user->name,
                'slug' => Str::slug($user->name).'-'.$user->id,
                'is_personal' => true,
                'created_at' => $now,
                'updated_at' => $now,
            ]);
            DB::table('team_members')->insert([
                'team_id' => $teamId, 'user_id' => $user->id, 'role' => 'owner', 'created_at' => $now, 'updated_at' => $now,
            ]);
            DB::table('users')->where('id', $user->id)->update(['current_team_id' => $teamId, 'is_operator' => true]);
        }
    }

    public function down(): void
    {
        Schema::table('users', function (Blueprint $table): void {
            $table->dropColumn('is_operator');
        });
    }
};
