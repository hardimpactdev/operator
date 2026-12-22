"""Helpers without torch (the protocol test imports them on a Mac)."""
import hashlib

import numpy as np


RATE = 16000
MAX_STREAM_SECONDS = 1800


def pcm_audio(pcm: bytearray, start: int = 0, end: int | None = None, dtype=np.float32) -> np.ndarray:
    """Normalize the requested int16 samples in one owned array; pcm can grow again on return."""
    raw = memoryview(pcm)[2 * start:None if end is None else 2 * end]
    audio = np.frombuffer(raw, dtype="<i2").astype(dtype)
    audio *= 1 / 32768
    return audio


class Draft:
    """Guesses the next tokens of a text that mostly repeats `source` (an earlier pass's tokens, or
    the text a rewrite copies). A token that is not the expected one is looked for near the
    cursor (a word dropped, or the cursor was one off). A token that is not there at all was
    either added (the source goes on where it was) or put in the place of one (the source goes
    on one later): the draft assumes what the last such token turned out to be, `added` at first."""

    REACH = 24

    def __init__(self, source: list[int], added: bool = False):
        self.source = list(source)
        self.cursor = 0
        self.seen = 0
        self.added = added
        self.unknown: int | None = None  # the cursor where the last token was not in the source

    def next(self, out: list[int], limit: int) -> list[int]:
        """The tokens expected after the new tokens `out`, at most `limit`."""
        source = self.source
        for token in out[self.seen:]:
            at, self.unknown = self.unknown, None
            if at is not None:
                # What the token before was: the source went on at `at` (added) or after it (changed).
                if at < len(source) and source[at] == token:
                    self.added, self.cursor = True, at + 1
                    continue
                if at + 1 < len(source) and source[at + 1] == token:
                    self.added, self.cursor = False, at + 2
                    continue
            if self.cursor < len(source) and source[self.cursor] == token:
                self.cursor += 1
                continue
            ahead = range(self.cursor, min(len(source), self.cursor + self.REACH))
            behind = range(max(0, self.cursor - 3), self.cursor)
            found = next((j for j in ahead if source[j] == token), None)
            if found is None:
                found = next((j for j in behind if source[j] == token), None)
            if found is not None:
                self.cursor = found + 1
            else:
                self.unknown = at if at is not None else self.cursor
                self.cursor = min(len(source), self.unknown + (0 if self.added else 1))
        self.seen = len(out)
        return source[self.cursor : self.cursor + limit] if limit > 0 else []


class Cancelled(Exception):
    """Work for a pause that a later request made obsolete was stopped between two model calls."""


def log(message: str) -> None:
    print(f"operator-server: {message}", flush=True)


def prefix_hash(ids: list[int]) -> str:
    """The key of a prefilled decision prefix: SHA-256 of the ids as little-endian int32, 32 hex digits
    (ServerClient.prefixHash computes the same)."""
    return hashlib.sha256(np.asarray(ids, dtype="<i4").tobytes()).hexdigest()[:32]


def choose(p: list[float], threshold: float) -> int:
    """TermDecision.choose: the likeliest term when its probability is at least `threshold`, else 0 (keep)."""
    if len(p) < 2:
        return 0
    term = 1 + max(range(len(p) - 1), key=lambda k: p[k + 1])
    return term if p[term] >= threshold else 0
