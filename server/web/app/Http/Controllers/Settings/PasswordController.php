<?php

declare(strict_types=1);

namespace App\Http\Controllers\Settings;

use App\Http\Controllers\Controller;
use Illuminate\Http\RedirectResponse;

class PasswordController extends Controller
{
    /**
     * The password form is on the security page, and Keyring saves it.
     */
    public function edit(): RedirectResponse
    {
        return to_route('settings.security.edit');
    }
}
