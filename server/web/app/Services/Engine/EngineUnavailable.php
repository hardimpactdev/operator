<?php

declare(strict_types=1);

namespace App\Services\Engine;

use RuntimeException;

/** The engine's admin API did not answer, or refused the admin token. */
class EngineUnavailable extends RuntimeException {}
