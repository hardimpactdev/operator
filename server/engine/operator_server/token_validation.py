"""Check client token IDs on the CPU before touching model or CUDA state."""
import math

MAX_TOKENS = 2048


def token_ids(ids, vocab_size: int, *, empty: bool = False, limit: int = MAX_TOKENS) -> None:
    if not isinstance(ids, list) or (not empty and not ids) or len(ids) > limit:
        raise ValueError(f"expected {'0' if empty else '1'}…{limit} token IDs")
    if any(type(i) is not int or not 0 <= i < vocab_size for i in ids):
        raise ValueError(f"token IDs must be integers in 0…{vocab_size - 1}")


def positions(count: int, maximum: int = MAX_TOKENS) -> None:
    if count > maximum:
        raise ValueError(f"the request needs {count} positions, the buffers hold {maximum}")


def decision(ids, items, threshold, vocab_size: int, prefix_length: int) -> None:
    token_ids(ids, vocab_size)
    if not isinstance(items, list) or not 1 <= len(items) <= MAX_TOKENS:
        raise ValueError("expected a nonempty list of decision items")
    if not math.isfinite(threshold) or not 0 <= threshold <= 1:
        raise ValueError("threshold must be between 0 and 1")
    count = prefix_length + len(ids)
    for index, item in enumerate(items):
        if not isinstance(item, dict):
            raise ValueError("expected decision items with forced and allowed token IDs")
        token_ids(item.get('forced'), vocab_size, empty=True)
        token_ids(item.get('allowed'), vocab_size)
        count += len(item['forced']) + (1 if index else 0)
    positions(count)


def rewrite(ids, limit, stop, drafts, vocab_size: int, prefix_length: int) -> None:
    token_ids(ids, vocab_size)
    token_ids(stop, vocab_size, empty=True)
    if type(limit) is not int or not 1 <= limit <= 512:
        raise ValueError("rewrite limit must be in 1…512")
    if drafts is not None:
        if not isinstance(drafts, list) or len(drafts) > MAX_TOKENS:
            raise ValueError("expected a list of draft token arrays")
        for draft in drafts:
            token_ids(draft, vocab_size, empty=True)
        if sum(map(len, drafts)) > MAX_TOKENS * 4:
            raise ValueError("too many draft tokens")
    positions(prefix_length + len(ids) + limit)
