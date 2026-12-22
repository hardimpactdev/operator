"""Server settings the web UI changes (admin API), kept in <data>/settings.json.

`weights`: the model precision. `auto` (default) picks 16-bit on cards with AUTO_BF16_GB or more and
8-bit Dictionary decisions (Qwen; speech stays 16-bit) below that, so the server fits a 16 GB card.
`bf16` and `int8` fix the choice. The environment
variable OPERATOR_SERVER_WEIGHTS overrides the file and makes the setting read-only. A change takes
effect when the engine restarts, which loads the models again.
"""
from __future__ import annotations

import json
from pathlib import Path
from .environment import env

WEIGHT_MODES = ("auto", "bf16", "int8")
AUTO_BF16_GB = 20.0


def load(data: Path) -> dict:
    path = data / "settings.json"
    try:
        loaded = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return loaded if isinstance(loaded, dict) else {}


def save(data: Path, settings: dict) -> None:
    data.mkdir(parents=True, exist_ok=True)
    path = data / "settings.json"
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(settings, indent=1))
    tmp.replace(path)


def fixed_weights() -> str | None:
    """The environment's choice, which the web UI cannot change."""
    value = env("OPERATOR_SERVER_WEIGHTS", "").strip()
    return value or None


def weight_mode(data: Path) -> str:
    mode = fixed_weights() or load(data).get("weights", "auto")
    return mode if mode in WEIGHT_MODES or fixed_weights() else "auto"


def resolve(mode: str, card_bytes: int) -> tuple[str, str]:
    """The precision to load (bf16 or int8) and why."""
    card_gb = card_bytes / 1e9
    if mode != "auto":
        return mode, "set by the operator"
    if card_gb >= AUTO_BF16_GB:
        return "bf16", f"auto: {card_gb:.0f} GB card"
    return "int8", f"auto: {card_gb:.0f} GB card (below {AUTO_BF16_GB:.0f} GB: 8-bit Dictionary model)"
