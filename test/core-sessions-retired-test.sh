#!/bin/zsh
# core-sessions-retired-test.sh — the standing sessions stay retired, and the
# machinery that builds them still works when a row is uncommented.
#
# Runs both readers of core-sessions.txt (`ensure_core_sessions` in cs.sh and
# startup.sh) under a throwaway HOME, with tmux on its own socket, so it never
# touches real sessions.

set -u
SCRIPT_DIR=${0:a:h}
REPO_DIR=${SCRIPT_DIR:h}
REAL_TMUX=$(command -v tmux) || { echo "FAIL: tmux not installed"; exit 1 }

pass=0
fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok   - $1"; else fail=$((fail+1)); echo "  FAIL - $1 (expected '$3', got '$2')"; fi }

FAKE_HOME=$(mktemp -d)
SOCK="core-sessions-test-$$"
trap '"$REAL_TMUX" -L "$SOCK" kill-server 2>/dev/null; rm -rf "$FAKE_HOME"' EXIT
BASE="$FAKE_HOME/code/dvddgn"
mkdir -p "$BASE/dotfiles" "$BASE/workspace-app" "$FAKE_HOME/bin"
printf '#!/bin/bash\nunset TMUX\nexec "%s" -L "%s" -f /dev/null "$@"\n' "$REAL_TMUX" "$SOCK" > "$FAKE_HOME/bin/tmux"
chmod +x "$FAKE_HOME/bin/tmux"
LIST="$BASE/dotfiles/core-sessions.txt"

{ echo 'TMUX_PROJECT=""'; echo "CORE_SESSIONS=\"$LIST\""
  awk '/^ensure_core_sessions\(\) \{/,/^\}/' "$REPO_DIR/bin/cs.sh"
  echo 'ensure_core_sessions'; } > "$FAKE_HOME/ensure.sh"
grep -q 'new-session' "$FAKE_HOME/ensure.sh" || { echo "FAIL: could not extract ensure_core_sessions"; exit 1 }

run() { HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" "$@" > /dev/null 2>&1 }
sessions() { "$REAL_TMUX" -L "$SOCK" ls -F '#{session_name}' 2>/dev/null | paste -sd, - }
reset() { "$REAL_TMUX" -L "$SOCK" kill-server 2>/dev/null; sleep 0.3 }

echo "1. the list as committed creates nothing"
cp "$REPO_DIR/core-sessions.txt" "$LIST"
run bash "$FAKE_HOME/ensure.sh";                    check "cs iterm path" "$(sessions)" ""
reset
run zsh "$REPO_DIR/bin/startup.sh" --no-code;       check "up" "$(sessions)" ""
reset

echo "2. uncommenting a row brings that session back"
sed -E 's/^# (ws +\|)/\1/; s/health:[^,]*/health/' "$REPO_DIR/core-sessions.txt" > "$LIST"
run bash "$FAKE_HOME/ensure.sh";                    check "cs iterm path" "$(sessions)" "ws"
reset
run zsh "$REPO_DIR/bin/startup.sh" --no-code;       check "up" "$(sessions)" "ws"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
