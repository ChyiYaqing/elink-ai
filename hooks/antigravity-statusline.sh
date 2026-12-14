#!/bin/sh
# Antigravity CLI statusLine helper for elink-ai. Requires Python 3.
# The Mac app only reads ~/.cache/statusline; the TUI reads the directory of its
# [paths].statusline_cache, so ELINK_STATUSLINE_DIR must match that when set.
# An optional argument is the status line command to keep: it receives the same
# JSON, and only its output is shown.
set -eu

hook="$(dirname "$0")/antigravity-statusline.py"
[ -n "${1:-}" ] || exec python3 "$hook"

input=$(cat)
printf '%s' "$input" | python3 "$hook" >/dev/null 2>&1 || :
printf '%s' "$input" | sh -c "$1"
