# Operator server: Operator's speech models on an NVIDIA GPU, and the web UI to manage it (server/README.md).

# The web UI: PHP dependencies and the frontend build (Vite+ runs on Node; Wayfinder runs artisan
# during the build).
FROM php:8.5-cli-bookworm AS web
RUN apt-get update && apt-get install -y --no-install-recommends git unzip && rm -rf /var/lib/apt/lists/*
COPY --from=node:24-bookworm-slim /usr/local/bin/node /usr/local/bin/node
COPY --from=oven/bun:1 /usr/local/bin/bun /usr/local/bin/bun
COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer
WORKDIR /web
COPY web/composer.json web/composer.lock ./
# ext-sockets and ext-zip: only dev tools need them (Pest's browser plugin, laravel/vet).
RUN composer install --no-interaction --no-scripts --no-autoloader --prefer-dist --ignore-platform-req=ext-sockets --ignore-platform-req=ext-zip
COPY web/package.json web/bun.lock ./
RUN bun install --frozen-lockfile
COPY web/ ./
# Dev packages (Wayfinder's generator) run during the build; the image keeps only the rest.
RUN mkdir -p storage/framework/cache storage/framework/sessions storage/framework/views storage/logs bootstrap/cache \
 && composer install --no-interaction --prefer-dist --ignore-platform-req=ext-sockets --ignore-platform-req=ext-zip && node_modules/.bin/vp build \
 && composer install --no-interaction --prefer-dist --no-dev --optimize-autoloader \
 && rm -rf node_modules storage && ln -s /data/web/storage storage

# FrankenPHP (static build, PHP 8.5) serves the UI in the final image.
FROM debian:bookworm-slim AS frankenphp
ARG FRANKENPHP_VERSION=1.13.6
ARG FRANKENPHP_SHA256=f0639ab1cdb0dd8c311c1d37b3278952b3c2b328106e09672b23f344f01d110a
ADD --checksum=sha256:${FRANKENPHP_SHA256} --chmod=755 \
    https://github.com/php/frankenphp/releases/download/v${FRANKENPHP_VERSION}/frankenphp-linux-x86_64 /frankenphp

FROM python:3.12-slim
# Triton (flash-linear-attention's kernels) builds a small launcher with the C compiler; ffmpeg
# decodes uploads to the OpenAI-compatible endpoint (openai_api.py).
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev ffmpeg && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY engine/requirements.txt .
RUN pip install --no-cache-dir --index-url https://download.pytorch.org/whl/cu128 torch==2.11.0 \
 && pip install --no-cache-dir -r requirements.txt
COPY --from=frankenphp /frankenphp /usr/local/bin/frankenphp
COPY docker/php docker/artisan /usr/local/bin/
# Sign-in checks Ed25519 passkeys with sodium; a FrankenPHP build without it must not ship.
RUN frankenphp php-cli -r 'exit(extension_loaded("sodium") ? 0 : 1);'
COPY --from=web /web /app/web
COPY docker/Caddyfile docker/entrypoint.sh docker/import-sign-in-methods.sh docker/prune-devices.sh docker/environment.sh /app/
COPY engine/operator_server ./operator_server
ENV HF_HOME=/models PYTHONUNBUFFERED=1 HF_HUB_DISABLE_TELEMETRY=1 TRITON_CACHE_DIR=/data/triton
# The web UI (server/web): state in /data/web, the engine's admin API inside the container.
ENV APP_NAME="Operator Server" APP_ENV=production APP_DEBUG=false FORCE_HTTPS=false LOG_CHANNEL=stderr \
    DB_CONNECTION=sqlite DB_DATABASE=/data/web/database.sqlite SESSION_DRIVER=database CACHE_STORE=file \
    QUEUE_CONNECTION=sync MAIL_MAILER=log LARAVEL_TOOLBAR_ENABLED=false LARAVEL_TOOLBAR_AGENTATION_ENABLED=false
EXPOSE 12330 12331 12332
HEALTHCHECK --interval=30s --timeout=5s --start-period=600s \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:12330/health', timeout=3)"
CMD ["/app/entrypoint.sh"]
