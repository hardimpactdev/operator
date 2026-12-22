<?php

namespace App\Providers;

use App\Http\Middleware\RequireSensitiveActionConfirmation;
use App\Models\User;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Support\Facades\Gate;
use Illuminate\Support\Facades\Vite;
use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    /**
     * Register any application services.
     */
    #[\Override]
    public function register(): void
    {
        //
    }

    /**
     * Bootstrap any application services.
     */
    public function boot(): void
    {
        config([
            'passkeys.management_middleware' => [RequireSensitiveActionConfirmation::class],
        ]);

        // Operators run the platform: the engine, its GPUs and its clients.
        Gate::define('operate', fn (User $user): bool => $user->is_operator);

        Model::preventLazyLoading(! app()->isProduction());
        Model::preventAccessingMissingAttributes();
        Model::unguard();

        if (app()->isProduction()) {
            Vite::prefetch();
        }
    }
}
