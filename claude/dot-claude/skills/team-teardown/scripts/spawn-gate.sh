#!/usr/bin/env bash
# spawn-gate.sh — PreToolUse hook (matcher: Agent). Refuses a TEAMMATE spawn
#   while this session has idle teammates and no reconcile has run recently,
#   so the orchestrator decides reuse-or-reap once for the whole batch.
#
#   exit 0 allow  ·  exit 2 refuse (reason on stderr, delivered to the model)
#
#   FAILS OPEN: any error allows. A broken gate that blocked every spawn
#   machine-wide is far worse than one skipped reconcile.
set -uo pipefail
trap 'exit 0' ERR

# Drain stdin FIRST, before any early exit. Exiting without reading leaves the
# writer's pipe with no reader: it dies of SIGPIPE (141), and under pipefail that
# becomes the pipeline's status. Claude Code writes the payload into the same
# kind of pipe. Every other hook in this project already reads stdin first.
payload="$(cat 2>/dev/null)" || payload=""
command -v jq >/dev/null 2>&1 || exit 0
printf '%s' "$payload" | jq -e . >/dev/null 2>&1 || exit 0

field(){ printf '%s' "$payload" | jq -r "$1 // empty" 2>/dev/null || true; }
name="$(field '.tool_input.name')"
[ -n "$name" ] || exit 0                                   # unnamed -> subagent, not teammate
[ -z "$(field '.tool_input.isolation')" ] || exit 0         # isolation -> not a teammate
[ -z "$(field '.agent_id')" ] || exit 0                     # called from a subagent
sid="$(field '.session_id')"; [ -n "$sid" ] || exit 0
want_cwd="$(field '.cwd')"
want_type="$(field '.tool_input.subagent_type')"; [ -n "$want_type" ] || want_type="general-purpose"

# Teammates load the same global hooks; a teammate cannot spawn teammates.
# Ancestry walk: keep in sync with dispatch-nudge.sh, session-start.sh
# (self_is_teammate) and team-state.sh's _TS_AWK_PARSE anchor (claude prefix,
# claude-code/, or a native-installer argv[0] .../claude/versions/<ver>).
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

. "$(cd "$(dirname "$0")" && pwd)/team-state.sh" || exit 0
sid8="$(printf '%s' "$sid" | cut -c1-8)"
dir="$(ts_resolve_team_dir "$sid8")" || exit 0
[ -n "$dir" ] || exit 0
idle="$(ts_classify "$dir" | awk -F'\t' '$4 == "idle"')" || exit 0
[ -n "$idle" ] || exit 0

WINDOW="${TEAM_RECONCILE_WINDOW:-120}"
MARK="${TEAM_RECONCILE_DIR:-$HOME/.claude/state/team-reconcile}/$sid"
if [ -f "$MARK" ]; then
  # Unreadable mtime (both stat forms fail) -> allow: the gate fails open.
  # Defaulting mt to 0 would read as "ancient" and refuse (fail closed).
  now="$(date +%s)"; mt="$(stat -c %Y "$MARK" 2>/dev/null || stat -f %m "$MARK" 2>/dev/null)" || exit 0
  case "$mt" in ''|*[!0-9]*) exit 0 ;; esac
  [ $((now - mt)) -lt "$WINDOW" ] && exit 0
fi

{
  printf 'Spawn refused until you reconcile: this session has idle teammates.\n'
  while IFS="$(printf '\t')" read -r n t c s; do
    [ -n "$n" ] || continue
    if [ "$c" = "$want_cwd" ] && [ "$t" = "$want_type" ]; then
      printf '  - %s (%s, %s) — reusable for this spawn: SendMessage it instead\n' "$n" "$t" "$c"
    else
      printf '  - %s (%s, %s)\n' "$n" "$t" "$c"
    fi
  done <<< "$idle"
  printf 'Reconcile once for the whole batch: reuse the reusable ones via SendMessage, then\n'
  printf '  ~/.claude/skills/team-teardown/scripts/reap-teammates.sh --idle --keep <reused,...> --yes\n'
  printf '  (omit --keep if you reused none)\n'
  printf 'then re-issue only the spawns you still need.\n'
} >&2
exit 2
