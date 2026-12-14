#!/bin/sh
# Antigravity CLI statusLine helper for elink-ai. Requires Python 3.
# The Mac app only reads ~/.cache/statusline; the TUI reads the directory of its
# [paths].statusline_cache, so ELINK_STATUSLINE_DIR must match that when set.
# An optional argument is the status line command to keep: it receives the same
# JSON, and only its output is shown.
set -eu

# Keep this search order in sync with AntigravityStatusline.pythonCandidates.
find_python() {
    IFS=:
    set -f
    for dir in ${PATH:-} /opt/homebrew/bin /usr/local/bin \
        /Library/Developer/CommandLineTools/usr/bin /Applications/Xcode.app/Contents/Developer/usr/bin
    do
        case "$dir" in /*) ;; *) continue ;; esac
        candidate="$dir/python3"
        [ -f "$candidate" ] && [ -x "$candidate" ] || continue
        # Apple's launcher can open the developer tools installer.
        if [ -x /usr/bin/xcode-select ] && [ "$candidate" -ef /usr/bin/python3 ]; then continue; fi
        major=$("$candidate" -S -c 'import sys; print(sys.version_info.major)' </dev/null 2>/dev/null) || continue
        [ "$major" = 3 ] || continue
        printf '%s' "$candidate"
        return 0
    done
    return 1
}

hook="$(dirname "$0")/antigravity-statusline.py"
python=$(find_python) || python=
if [ -z "${1:-}" ]; then
    [ -n "$python" ] || exit 127
    exec "$python" "$hook"
fi

# Command substitution strips trailing newlines unless a sentinel follows them.
input=$(cat; printf x)
input=${input%x}
if [ -n "$python" ]; then
    printf '%s' "$input" | "$python" "$hook" >/dev/null 2>&1 || :
fi
printf '%s' "$input" | sh -c "$1"
