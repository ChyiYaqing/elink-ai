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
    write_snapshot(tmp_path, expired)

    cached = read_snapshot(tmp_path)
    assert cached["quota"]["gemini-weekly"] == active["quota"]["gemini-weekly"]
    assert cached["model"] == expired["model"]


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
