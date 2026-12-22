<!DOCTYPE html>
<html lang="{{ str_replace('_', '-', app()->getLocale()) }}" @class(['dark' => ($appearance ?? 'light') === 'dark'])>
    <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">

        <link rel="icon" type="image/x-icon" href="/favicon.ico?v={{ substr(hash_file('sha256', public_path('favicon.ico')), 0, 12) }}">
        <link rel="icon" type="image/svg+xml" sizes="any" href="/favicon.svg?v={{ substr(hash_file('sha256', public_path('favicon.svg')), 0, 12) }}">
        <link rel="apple-touch-icon" href="/apple-touch-icon.png?v={{ substr(hash_file('sha256', public_path('apple-touch-icon.png')), 0, 12) }}">

        <link rel="preload" href="{{ Vite::asset('resources/fonts/inter-variable-latin.woff2') }}" as="font" type="font/woff2" crossorigin>

        <script nonce="{{ Vite::cspNonce() }}">
            (function() {
                var appearance = '{{ $appearance ?? "light" }}';

                if (appearance === 'system') {
                    var prefersDark = window.matchMedia('(prefers-color-scheme: dark)').matches;

                    if (prefersDark) {
                        document.documentElement.classList.add('dark');
                    }
                }
            })();
        </script>
        <style nonce="{{ Vite::cspNonce() }}">
            /* Dark mode only: unlayered, this beats the theme's colours in light mode too. */
            html.dark,
            html.dark body {
                background-color: #1c1c1e;
                color: #f5f5f7;
            }
        </style>
        @viteReactRefresh
        @vite(['resources/js/app.tsx'])
        <x-inertia::head>
            <title>{{ config('app.name', 'Operator Server') }}</title>
        </x-inertia::head>
    </head>
    <body class="font-sans antialiased">
        <x-inertia::app />
    </body>
</html>
