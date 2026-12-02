"""Write Antigravity statusLine payloads for Elink AI."""

from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import stat
import sys
import tempfile


WEEKLY_BUCKETS = ("gemini-weekly", "3p-weekly")
FIVE_HOUR_BUCKETS = (
    ("gemini-5h", "gemini-weekly"),
    ("3p-5h", "3p-weekly"),
)


def quota_entry(payload, name):
    quota = payload.get("quota")
    bucket = quota.get(name) if isinstance(quota, dict) else None
    if not isinstance(bucket, dict) or bucket.get("disabled") is True:
        return None
    key = "remaining_fraction" if "remaining_fraction" in bucket else "remainingFraction"
    remaining = bucket.get(key)
    reset = bucket.get("reset_time") or bucket.get("resetTime")
    if isinstance(remaining, bool) or not isinstance(reset, str):
        return None
    try:
        remaining = float(remaining)
        reset = datetime.fromisoformat(reset.replace("Z", "+00:00"))
    except (TypeError, ValueError, OverflowError):
        return None
    if reset.tzinfo is not None and 0 <= remaining <= 1:
        return bucket, key, remaining, reset
    return None


def _restore_bucket(old_bucket, old_reset, now):
    restored = old_bucket.copy()
    for countdown in ("reset_in_seconds", "resetInSeconds"):
        if countdown in restored:
            restored[countdown] = max(0, int((old_reset - now).total_seconds()))
    return restored


def preserve_quota_usage(previous, incoming, now):
    email = incoming.get("email")
    if not isinstance(previous, dict) or not isinstance(email, str) or not email.strip():
        return
    if previous.get("email") != email or previous.get("plan_tier") != incoming.get("plan_tier"):
        return
    for name in WEEKLY_BUCKETS:
        old = quota_entry(previous, name)
        new = quota_entry(incoming, name)
        if old is None or new is None:
            continue
        old_bucket, _, old_remaining, old_reset = old
        bucket, key, remaining, reset = new
        # Repaints from other sessions have no quota observation timestamp. Within
        # the same active window, keep the lowest remaining fraction seen so far;
        # never let an earlier window overwrite a newer active window (including
        # after an early reset when old_reset > reset > now).
        if old_reset == reset and reset > now and old_remaining < remaining:
            bucket[key] = old_remaining
        elif old_reset > now and old_reset > reset:
            incoming["quota"][name] = _restore_bucket(old_bucket, old_reset, now)

    incoming_quota = incoming.get("quota")
    if not isinstance(incoming_quota, dict):
        return
    for name, weekly_name in FIVE_HOUR_BUCKETS:
        old = quota_entry(previous, name)
        if old is None:
            continue
        old_bucket, _, old_remaining, old_reset = old
        if old_reset <= now:
            continue
        raw_new = incoming_quota.get(name)
        if isinstance(raw_new, dict) and raw_new.get("disabled") is True:
            # 5h is legitimately disabled only when its paired weekly pool is exhausted.
            merged_weekly = quota_entry(incoming, weekly_name)
            if merged_weekly is not None and merged_weekly[3] > now and merged_weekly[2] == 0:
                continue
            incoming_quota[name] = _restore_bucket(old_bucket, old_reset, now)
            continue
        new = quota_entry(incoming, name)
        if new is None:
            continue
        bucket, key, remaining, reset = new
        if old_reset == reset and old_remaining < remaining:
            bucket[key] = old_remaining
        elif old_reset > reset:
            incoming_quota[name] = _restore_bucket(old_bucket, old_reset, now)


def _stable_quota(payload):
    quota = payload.get("quota")
    if not isinstance(quota, dict):
        return None
    normalized = {}
    for name, bucket in quota.items():
        if isinstance(bucket, dict):
            normalized[name] = {
                k: v for k, v in bucket.items()
                if k not in ("reset_in_seconds", "resetInSeconds")
            }
        else:
            normalized[name] = bucket
    return (payload.get("email"), payload.get("plan_tier"), normalized)


def update_cache(payload, directory):
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / "antigravity.json"
    lock = directory / "antigravity.lock"
    flags = os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(lock, os.O_RDWR | os.O_CREAT | flags, 0o600), "rb") as held_lock:
        if not stat.S_ISREG(os.fstat(held_lock.fileno()).st_mode):
            return
        fcntl.flock(held_lock, fcntl.LOCK_EX)
        try:
            with os.fdopen(os.open(target, os.O_RDONLY | flags), encoding="utf-8") as cached:
                previous = json.load(cached) if stat.S_ISREG(os.fstat(cached.fileno()).st_mode) else None
        except (OSError, ValueError):
            previous = None
        preserve_quota_usage(previous, payload, datetime.now(timezone.utc))
        # Avoid touching mtime on idle/stale repaints whose effective quota did not change;
        # mac-app and cluster sync use mtime as fetchedAt/freshness.
        if isinstance(previous, dict) and _stable_quota(previous) == _stable_quota(payload):
            return

        fd, temporary = tempfile.mkstemp(prefix="antigravity.json.", dir=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                json.dump(payload, output, separators=(",", ":"))
            os.replace(temporary, target)
        finally:
            Path(temporary).unlink(missing_ok=True)


def main():
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return
    if not isinstance(payload, dict):
        return
    quota = payload.get("quota")
    if isinstance(quota, dict) and quota:
        directory = os.environ.get("ELINK_STATUSLINE_DIR") or Path.home() / ".cache/statusline"
        update_cache(payload, Path(directory))
    model = payload.get("model")
    if isinstance(model, dict) and isinstance(model.get("display_name"), str):
        print("".join(char for char in model["display_name"] if char.isprintable()))


if __name__ == "__main__":
    main()
