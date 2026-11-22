#!/usr/bin/env bash
# session-end.sh — SessionEnd hook: log-only. Teammates now stay alive
#   between batches for reuse; teardown happens at the next spawn via
#   reap-teammates.sh --idle (enforced by the spawn gate), not at session
#   end. This hook runs the reaper as a --from-hook dry run and logs what it
#   would have reaped -- it never signals a process and never removes a
#   pane. Always exits 0. A SessionEnd hook has no decision control, so the
#   exit code matters only as evidence -- which is the point of the log.
#
#   Writes TWO lines, not one, and writes the first BEFORE invoking the
#   reaper: a hook killed at its timeout budget mid-run would otherwise
#   leave no trace at all, making a partial run indistinguishable from "the
#   hook never ran" -- exactly the kind of confound this log exists to rule
#   out. A start line with no matching completion line is now itself
#   unambiguous evidence of an interrupted run.
set -uo pipefail

LOG="${TEAM_TEARDOWN_LOG:-$HOME/.claude/logs/team-teardown.log}"
REAPER="$HOME/.claude/skills/team-teardown/scripts/reap-teammates.sh"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

payload="$(cat || true)"
reason="$(printf '%s' "$payload" | jq -r '.reason // "?"' 2>/dev/null || echo '?')"

printf '[%s] SessionEnd (log-only) start reason=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$reason" \
  >> "$LOG" 2>/dev/null || true

out="$(printf '%s' "$payload" | "$REAPER" --from-hook 2>&1)"; rc=$?

{
  printf '%s\n' "$out"
  printf '[%s] SessionEnd (log-only) end rc=%s — teammates listed above were left running for reuse\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$rc"
} >> "$LOG" 2>/dev/null || true
exit 0
