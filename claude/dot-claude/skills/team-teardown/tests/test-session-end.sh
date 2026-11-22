#!/usr/bin/env bash
# test-session-end.sh — tests for session-end.sh, the SessionEnd hook wrapper
# around reap-teammates.sh. Run: bash test-session-end.sh
#
# Every case below stubs REAP_PS to a fake process table (most with zero
# rows, one with a single fully-fabricated row), so the reaper it calls can
# never match a real teammate process regardless of payload -- this suite
# must never be run with a payload scoped to a real live session. The
# script only ever runs the reaper as a --from-hook dry run (no --yes), so
# it never signals a process or touches tmux either way; REAP_TMUX is
# stubbed below purely as defense in depth, and the log-only case also
# stubs REAP_SIGNAL/REAP_SIGNAL_TREE for the same reason.
set -uo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)/session-end.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected [$3] got [$2]"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# Sanitize inherited env: REAP_PS/REAP_SESSIONS_DIR/REAP_TEAMS_DIR are
# exported below unconditionally, but REAP_GRACE is validated by
# reap-teammates.sh on every invocation regardless of --yes -- an inherited
# non-numeric REAP_GRACE would turn every case below that doesn't set it
# inline (all but the "killed mid-reap" one) into an unexpected exit 64.
unset REAP_GRACE REAP_SIGNAL REAP_SIGNAL_TREE REAP_ALIVE

# Fake process table: no rows at all, ever. No real PID can appear here.
cat > "$TMP/ps-none" <<'PS'
#!/usr/bin/env bash
true
PS
chmod +x "$TMP/ps-none"
export REAP_PS="$TMP/ps-none"
export REAP_SESSIONS_DIR="$TMP/sessions"
export REAP_TEAMS_DIR="$TMP/teams"
mkdir -p "$TMP/sessions" "$TMP/teams"

# session-end.sh always calls the REAL reap-teammates.sh (as a --from-hook
# dry run, never --yes). Stub REAP_TMUX anyway, purely as defense in depth,
# so this suite never touches the real tmux server even if that changes.
cat > "$TMP/fake-tmux-noop" <<'PS'
#!/usr/bin/env bash
exit 1
PS
chmod +x "$TMP/fake-tmux-noop"
export REAP_TMUX="$TMP/fake-tmux-noop"

LOG="$TMP/team-teardown.log"

# assert_two_line_structure <label> <log> — the wrapper writes a "start"
# line BEFORE invoking the reaper and an "end rc=..." line AFTER it returns
# (never merged into one line, never just the end line): a hook killed
# mid-reap should leave a start line with no matching completion line, which
# is only possible if the two writes are genuinely separate and ordered.
assert_two_line_structure() {
  label="$1"
  start_ln="$(grep -n 'SessionEnd (log-only) start reason=' "$LOG" | head -1 | cut -d: -f1)"
  end_ln="$(grep -n 'SessionEnd (log-only) end rc=' "$LOG" | head -1 | cut -d: -f1)"
  check "$label: exactly one start line" "$(grep -c 'SessionEnd (log-only) start reason=' "$LOG")" "1"
  check "$label: exactly one end line"   "$(grep -c 'SessionEnd (log-only) end rc='       "$LOG")" "1"
  if [ -n "$start_ln" ] && [ -n "$end_ln" ] && [ "$start_ln" -lt "$end_ln" ]; then
    ok "$label: start line precedes end line"
  else
    bad "$label: start line precedes end line" "start@$start_ln end@$end_ln"
  fi
}

echo "session-end: malformed payload -> exit 0, start line written even though rc is non-zero, end line carries rc"
rm -f "$LOG"
out=$(printf 'not json' | TEAM_TEARDOWN_LOG="$LOG" bash "$S")
rc=$?
check "exit 0 (malformed payload)" "$rc" "0"
assert_two_line_structure "malformed payload" "$LOG"
check "end line carries rc=69 (unresolvable session, non-zero)" "$(grep -c 'SessionEnd (log-only) end rc=69' "$LOG")" "1"

echo "session-end: valid payload, no teammates -> exit 0, both lines present, rc=0"
rm -f "$LOG"
# Fake session id, never a real live session -- REAP_PS above guarantees no
# match regardless, but keep the id itself fake too, belt and suspenders.
payload='{"session_id":"abc12345-1111-2222-3333-44444444444a","hook_event_name":"SessionEnd","reason":"other"}'
out=$(printf '%s' "$payload" | TEAM_TEARDOWN_LOG="$LOG" bash "$S")
rc=$?
check "exit 0 (valid payload, no teammates)" "$rc" "0"
assert_two_line_structure "no teammates" "$LOG"
check "start line records reason=other" "$(grep -c '(log-only) start reason=other' "$LOG")" "1"
check "end line carries rc=0" "$(grep -c 'SessionEnd (log-only) end rc=0' "$LOG")" "1"
check "log records no match" "$(grep -c 'No teammates matched' "$LOG")" "1"

echo "session-end: jq missing on PATH -> exit 0, both lines still present"
rm -f "$LOG"
NOJQ="$TMP/nojq"; mkdir -p "$NOJQ"
for tool in bash cat awk sed grep tr wc mktemp rm dirname cut kill ps mkdir date sort head basename sh env printf pkill; do
  path="$(command -v "$tool" 2>/dev/null)" || continue
  ln -sf "$path" "$NOJQ/$tool"
done
out=$(printf '%s' "$payload" | PATH="$NOJQ" TEAM_TEARDOWN_LOG="$LOG" REAP_PS="$TMP/ps-none" bash "$S")
rc=$?
check "exit 0 (no jq)" "$rc" "0"
assert_two_line_structure "no jq" "$LOG"

echo "session-end: killed mid-run -> log has a start line and NO completion line"
rm -f "$LOG"
# session-end.sh no longer acts (--yes is gone), so there is no grace-period
# wait to interrupt -- the reaper's --from-hook dry run returns as soon as
# REAP_PS returns. Make REAP_PS itself slow instead: the wrapper's start
# line is written BEFORE the reaper (and therefore REAP_PS) is even
# invoked, so backgrounding the wrapper, letting it get past that write and
# into the slow REAP_PS call, then SIGKILLing it, still isolates the same
# "interrupted between the two log writes" case. No `timeout`/`gtimeout`
# needed, so this is portable to a bare BSD or GNU userland alike.
cat > "$TMP/ps-eternal" <<'PS'
#!/usr/bin/env bash
sleep 3
echo "  9001 /opt/claude --agent-id eternal@session-eee99999 --agent-name eternal"
PS
chmod +x "$TMP/ps-eternal"
eternal_payload='{"session_id":"eee99999-0000-0000-0000-00000000000a","hook_event_name":"SessionEnd","reason":"other"}'
printf '%s' "$eternal_payload" | \
  REAP_PS="$TMP/ps-eternal" TEAM_TEARDOWN_LOG="$LOG" bash "$S" &
wpid=$!
sleep 1
kill -9 "$wpid" 2>/dev/null
wait "$wpid" 2>/dev/null
check "exactly one start line (interrupted run)" "$(grep -c 'SessionEnd (log-only) start reason=' "$LOG")" "1"
check "zero completion lines (interrupted run)"  "$(grep -c 'SessionEnd (log-only) end rc='       "$LOG")" "0"

echo "T-end-log-only: never signals, never removes a pane"
SIGLOG="$TMP/sig.log"; : > "$SIGLOG"
cat > "$TMP/sig" <<SIG
#!/bin/bash
echo "\$@" >> "$SIGLOG"
SIG
chmod +x "$TMP/sig"
cat > "$TMP/tmx" <<TMX
#!/bin/bash
echo "TMUX \$@" >> "$SIGLOG"
TMX
chmod +x "$TMP/tmx"
# Fake process table: one anchored teammate row, scoped to session abc12345
# (matching the payload's session_id below), never a real PID.
cat > "$TMP/ps-one-teammate" <<'PS'
#!/usr/bin/env bash
echo "  9401 /opt/claude --agent-id solo@session-abc12345 --agent-name solo --parent-session-id abc12345-0000-0000-0000-00000000000a"
PS
chmod +x "$TMP/ps-one-teammate"
printf '{"session_id":"abc12345-0000-0000-0000-00000000000a","reason":"other"}' \
  | REAP_PS="$TMP/ps-one-teammate" REAP_SIGNAL="$TMP/sig" REAP_SIGNAL_TREE="$TMP/sig" REAP_TMUX="$TMP/tmx" \
    REAP_ALIVE=true TEAM_TEARDOWN_LOG="$TMP/end.log" bash "$S"
check "T-end exit 0" "$?" "0"
check "T-end zero signals and zero tmux calls" "$(wc -l < "$SIGLOG" | tr -d ' ')" "0"
check "T-end logged the teammate still alive at exit" "$(grep -c 'would-reap' "$TMP/end.log")" "1"
check "T-end log says log-only" "$(grep -c 'log-only' "$TMP/end.log")" "2"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
