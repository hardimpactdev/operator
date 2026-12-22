"""Operator environment settings."""
import os


def env(name: str, default: str | None = None) -> str | None:
    """An explicitly set value wins, including an empty one."""
    return os.environ.get(name, default)
