#!/bin/sh
# Antigravity CLI statusLine helper for elink-ai. Requires Python 3.
# The Mac app only reads ~/.cache/statusline; the TUI reads the directory of its
# [paths].statusline_cache, so ELINK_STATUSLINE_DIR must match that when set.
set -eu

exec python3 "$(dirname "$0")/antigravity-statusline.py"
