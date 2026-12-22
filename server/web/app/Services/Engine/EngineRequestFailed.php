<?php

declare(strict_types=1);

namespace App\Services\Engine;

use RuntimeException;

/** The engine answered, but refused the request (unknown client, missing name, …). */
class EngineRequestFailed extends RuntimeException {}
