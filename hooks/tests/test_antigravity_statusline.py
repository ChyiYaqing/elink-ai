from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import subprocess


HOOK = Path(__file__).resolve().parents[1] / "antigravity-statusline.sh"


def snapshot(remaining, reset, *, email="gemini@example.test", plan="Pro", model="Gemini"):
    return {
        "email": email,
        "plan_tier": plan,
        "model": {"display_name": model},
        "quota": {
            "gemini-weekly": {"remaining_fraction": remaining, "reset_time": reset.isoformat()},
            "gemini-5h": {"remaining_fraction": 0.2},
        },
    }


def write_snapshot(cache_dir, payload):
    result = subprocess.run(
        [str(HOOK)], input=json.dumps(payload), text=True, capture_output=True, check=True,
        env={**os.environ, "ELINK_STATUSLINE_DIR": str(cache_dir)}, timeout=5,
    )
    return result.stdout.strip()


def read_snapshot(cache_dir):
    return json.loads((cache_dir / "antigravity.json").read_text())


def test_older_session_cannot_replace_exhausted_weekly_quota(tmp_path):
    reset = datetime.now(timezone.utc) + timedelta(days=4)
    fresh = snapshot(0, reset)
    older = snapshot(0.71524614, reset, model="Gemini Neon")
    older["quota"]["gemini-5h"]["remaining_fraction"] = 0.8

    write_snapshot(tmp_path, fresh)
    assert write_snapshot(tmp_path, older) == "Gemini Neon"

    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-weekly"] == fresh["quota"]["gemini-weekly"]
    assert cached["quota"]["gemini-5h"] == older["quota"]["gemini-5h"]
    assert cached["model"] == older["model"]


def test_weekly_quota_accepts_a_new_window_account_or_plan(tmp_path):
    reset = datetime.now(timezone.utc) + timedelta(days=4)
    same_window = snapshot(0, reset)
    newer_window = snapshot(1, reset + timedelta(days=7))
    other_account = snapshot(1, reset, email="other@example.test")
    other_plan = snapshot(1, reset, plan="Ultra")

    for new in (newer_window, other_account, other_plan):
        write_snapshot(tmp_path, same_window)
        write_snapshot(tmp_path, new)
        assert read_snapshot(tmp_path) == new


def test_expired_session_cannot_replace_the_active_weekly_window(tmp_path):
    now = datetime.now(timezone.utc)
    active = snapshot(0.9, now + timedelta(days=6))
    expired = snapshot(0, now - timedelta(days=1), model="Older Gemini session")

    write_snapshot(tmp_path, active)
    target = tmp_path / "antigravity.json"
    older_mtime = target.stat().st_mtime - 1800
    os.utime(target, (older_mtime, older_mtime))

    assert write_snapshot(tmp_path, expired) == "Older Gemini session"

    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-weekly"] == active["quota"]["gemini-weekly"]
    assert target.stat().st_mtime == older_mtime


def test_statusline_without_quota_keeps_the_cached_snapshot(tmp_path):
    reset = datetime.now(timezone.utc) + timedelta(days=4)
    cached = snapshot(0, reset)
    write_snapshot(tmp_path, cached)

    authenticating = {"model": {"display_name": "Gemini"}, "quota": {}}
    assert write_snapshot(tmp_path, authenticating) == "Gemini"
    assert read_snapshot(tmp_path) == cached


def test_non_regular_cache_is_replaced(tmp_path):
    os.mkfifo(tmp_path / "antigravity.json")
    payload = snapshot(0, datetime.now(timezone.utc) + timedelta(days=4))

    write_snapshot(tmp_path, payload)

    assert read_snapshot(tmp_path) == payload


def test_concurrent_snapshots_keep_the_highest_weekly_usage(tmp_path):
    reset = datetime.now(timezone.utc) + timedelta(days=4)
    with ThreadPoolExecutor(max_workers=8) as executor:
        list(executor.map(lambda fraction: write_snapshot(tmp_path, snapshot(fraction, reset)),
                          [0.4, 0, 0.7, 0.2, 0.5, 0.9, 0.6, 0.8] * 2))

    assert read_snapshot(tmp_path)["quota"]["gemini-weekly"]["remaining_fraction"] == 0


def test_older_session_cannot_replace_claude_gpt_weekly_quota(tmp_path):
    reset = datetime.now(timezone.utc) + timedelta(days=4)
    fresh = snapshot(0.5, reset)
    fresh["quota"]["3p-weekly"] = {"remaining_fraction": 0.6, "reset_time": reset.isoformat()}
    older = snapshot(0.5, reset)
    older["quota"]["3p-weekly"] = {"remaining_fraction": 0.9, "reset_time": reset.isoformat()}

    write_snapshot(tmp_path, fresh)
    write_snapshot(tmp_path, older)

    assert read_snapshot(tmp_path)["quota"]["3p-weekly"] == fresh["quota"]["3p-weekly"]


def test_older_session_cannot_replace_active_five_hour_quota(tmp_path):
    now = datetime.now(timezone.utc)
    weekly_reset = now + timedelta(days=6)
    five_hour_reset = now + timedelta(hours=3)
    fresh = snapshot(0.65, weekly_reset)
    fresh["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.4,
        "reset_time": five_hour_reset.isoformat(),
        "reset_in_seconds": 10800,
    }
    fresh["quota"]["3p-5h"] = {
        "remaining_fraction": 0.5,
        "reset_time": five_hour_reset.isoformat(),
    }

    write_snapshot(tmp_path, fresh)

    # Same 5h window with stale higher remaining_fraction
    same_window_stale = snapshot(0.65, weekly_reset)
    same_window_stale["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.85,
        "reset_time": five_hour_reset.isoformat(),
    }
    same_window_stale["quota"]["3p-5h"] = {
        "remaining_fraction": 0.9,
        "reset_time": five_hour_reset.isoformat(),
    }
    write_snapshot(tmp_path, same_window_stale)
    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-5h"]["remaining_fraction"] == 0.4
    assert cached["quota"]["3p-5h"]["remaining_fraction"] == 0.5

    # Expired 5h window from yesterday cannot wipe today's active 5h window
    expired_5h = snapshot(0.65, weekly_reset)
    expired_5h["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.56,
        "reset_time": (now - timedelta(days=1)).isoformat(),
        "reset_in_seconds": 0,
    }
    expired_5h["quota"]["3p-5h"] = {
        "remaining_fraction": 1,
        "reset_time": "1970-01-01T00:00:00Z",
        "reset_in_seconds": 0,
    }
    write_snapshot(tmp_path, expired_5h)
    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-5h"]["reset_time"] == five_hour_reset.isoformat()
    assert cached["quota"]["gemini-5h"]["remaining_fraction"] == 0.4
    assert cached["quota"]["3p-5h"]["reset_time"] == five_hour_reset.isoformat()


def test_early_reset_weekly_window_cannot_be_reverted_by_unexpired_older_session(tmp_path):
    now = datetime.now(timezone.utc)
    reset_after_early = snapshot(0.92, now + timedelta(days=6))
    stale_before_early = snapshot(0.0, now + timedelta(days=2))

    write_snapshot(tmp_path, reset_after_early)
    write_snapshot(tmp_path, stale_before_early)

    assert read_snapshot(tmp_path)["quota"]["gemini-weekly"] == reset_after_early["quota"]["gemini-weekly"]


def test_disabled_five_hour_rejected_when_stale_but_accepted_when_weekly_exhausted(tmp_path):
    now = datetime.now(timezone.utc)
    weekly_reset = now + timedelta(days=6)
    five_hour_reset = now + timedelta(hours=3)
    active = snapshot(0.65, weekly_reset)
    active["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.4,
        "reset_time": five_hour_reset.isoformat(),
    }
    write_snapshot(tmp_path, active)

    # Stale session from a prior exhausted window reports disabled=true while weekly is active
    stale_disabled = snapshot(0.8, weekly_reset)
    stale_disabled["quota"]["gemini-5h"] = {
        "remaining_fraction": 1,
        "reset_time": (now - timedelta(days=1)).isoformat(),
        "disabled": True,
    }
    write_snapshot(tmp_path, stale_disabled)
    assert read_snapshot(tmp_path)["quota"]["gemini-5h"]["remaining_fraction"] == 0.4
    assert "disabled" not in read_snapshot(tmp_path)["quota"]["gemini-5h"]

    # Legitimate exhaustion: weekly drops to 0 and 5h becomes disabled=true
    exhausted = snapshot(0, weekly_reset)
    exhausted["quota"]["gemini-5h"] = {
        "remaining_fraction": 1,
        "reset_time": five_hour_reset.isoformat(),
        "disabled": True,
    }
    write_snapshot(tmp_path, exhausted)
    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-weekly"]["remaining_fraction"] == 0
    assert cached["quota"]["gemini-5h"]["disabled"] is True


def test_idle_repaint_preserves_cache_mtime_until_quota_changes(tmp_path):
    now = datetime.now(timezone.utc)
    weekly_reset = now + timedelta(days=6)
    five_hour_reset = now + timedelta(hours=3)
    initial = snapshot(0.65, weekly_reset)
    initial["quota"]["gemini-weekly"]["reset_in_seconds"] = 500000
    initial["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.4,
        "reset_time": five_hour_reset.isoformat(),
        "reset_in_seconds": 10800,
    }
    write_snapshot(tmp_path, initial)

    target = tmp_path / "antigravity.json"
    older_mtime = target.stat().st_mtime - 3600
    os.utime(target, (older_mtime, older_mtime))

    # Idle repaint only ticks reset_in_seconds: must not refresh mtime
    idle = snapshot(0.65, weekly_reset)
    idle["quota"]["gemini-weekly"]["reset_in_seconds"] = 499400
    idle["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.4,
        "reset_time": five_hour_reset.isoformat(),
        "reset_in_seconds": 10200,
    }
    write_snapshot(tmp_path, idle)
    assert target.stat().st_mtime == older_mtime

    # Real quota consumption updates the file and advances mtime
    updated = snapshot(0.62, weekly_reset)
    updated["quota"]["gemini-5h"] = {
        "remaining_fraction": 0.35,
        "reset_time": five_hour_reset.isoformat(),
    }
    write_snapshot(tmp_path, updated)
    assert target.stat().st_mtime > older_mtime
    assert read_snapshot(tmp_path)["quota"]["gemini-5h"]["remaining_fraction"] == 0.35


def run_wrapper(cache_dir, command, payload):
    return subprocess.run(
        [str(HOOK), command], input=payload, capture_output=True, check=True,
        env={**os.environ, "ELINK_STATUSLINE_DIR": str(cache_dir)}, timeout=5,
    ).stdout


def test_wrapper_preserves_lines_including_trailing_blank_lines(tmp_path):
    command = r"""while IFS= read -r line; do printf '<%s>\n' "$line"; done"""
    assert run_wrapper(tmp_path, command, b"one\ntwo\n\n") == b"<one>\n<two>\n<>\n"


def test_wrapper_preserves_input_without_final_newline(tmp_path):
    payload = b'{"model":{"display_name":"hidden"}}'
    assert run_wrapper(tmp_path, "cat", payload) == payload


def test_wrapper_keeps_original_output_when_cache_write_fails(tmp_path):
    blocked = tmp_path / "file"
    blocked.touch()
    payload = b'{"quota":{"gemini-5h":{}}}\n'
    assert run_wrapper(blocked, "set -e; read -r line; echo \"$line\"", payload) == payload


def test_python_search_uses_path_and_skips_broken_shims(tmp_path):
    shim = tmp_path / "bin with spaces"
    shim.mkdir()
    python = shim / "python3"
    python.write_text('#!/bin/sh\nif [ "$1" = -S ]; then echo 3; else echo shim; fi\n')
    python.chmod(0o755)
    env = {**os.environ, "PATH": f"{shim}:{os.environ['PATH']}"}

    def run():
        return subprocess.run([str(HOOK)], input=b'{"model":{"display_name":"real"}}',
                              capture_output=True, env=env, check=True, timeout=5).stdout

    assert run() == b"shim\n"
    python.write_text("#!/bin/sh\necho 3\nexit 1\n")
    assert run() == b"real\n"
