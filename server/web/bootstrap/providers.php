<?php

use App\Providers\AppServiceProvider;
use App\Providers\FortifyServiceProvider;
use App\Providers\ToolbarConfigProvider;
use Laravel\Passkeys\PasskeysServiceProvider;

return [
    FortifyServiceProvider::class,
    AppServiceProvider::class,
    PasskeysServiceProvider::class,
    ToolbarConfigProvider::class,
];
