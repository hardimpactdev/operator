<?php

declare(strict_types=1);

namespace App\Http\Controllers;

use Illuminate\Http\RedirectResponse;

class HomeController extends Controller
{
    /** The overview is the start page; guests land on the login page from there. */
    public function show(): RedirectResponse
    {
        return redirect()->route('dashboard');
    }
}
