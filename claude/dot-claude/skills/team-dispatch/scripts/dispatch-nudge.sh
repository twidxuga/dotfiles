#!/usr/bin/env bash
# dispatch-nudge.sh — UserPromptSubmit hook: one line of dispatch policy beside
#   every prompt. The SessionStart policy lands once and ends up thousands of
#   tokens back in a long session; this keeps it adjacent. One line only —
#   additionalContext is reported (unverified) to accumulate on this event.
#   Silent inside teammates, which cannot spawn teammates. Always exits 0.
set -uo pipefail
cat >/dev/null 2>&1 || true
# Ancestry walk: keep in sync with session-start.sh (self_is_teammate),
# team-teardown's spawn-gate.sh and team-state.sh's _TS_AWK_PARSE anchor
# (claude prefix, claude-code/, or a native-installer argv[0]
# .../claude/versions/<ver>).
SELF_PS="${TEAM_DISPATCH_SELF_PS:-ps -ww -o command=}"
p=$$; i=0
while [ "$i" -lt 8 ]; do
  p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')" || break
  case "$p" in ""|1) break ;; esac
  cmd="$($SELF_PS -p "$p" 2>/dev/null)" || cmd=""
  case "$cmd" in *--agent-id*)
    bin="${cmd%%--agent-id*}"
    case "$bin" in "claude "*|*"/claude "*|*"claude-code/"*) exit 0 ;; esac
    # Native installer: argv[0] itself is .../claude/versions/<version>
    # (one non-empty path segment). Tested on argv[0] only, never later args.
    case "${cmd%% *}" in */claude/versions/|*/claude/versions/*/*) ;; */claude/versions/*) exit 0 ;; esac ;;
  esac
  i=$((i + 1))
done
printf '%s' '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"Fan out without asking (team-dispatch skill) when a request has two or more parts that can proceed independently: investigations, reviews, audits, comparisons, verification, or reading across several files. Spawn them as named teammates (Agent with name) in one message (reuse idle ones first); use unnamed subagents only for one-shot lookups. Before starting, state Lanes: ... or Inline: <reason>. Not for single-file edits, sequential steps, or anything needing approval midway."}}'
exit 0
