#!/usr/bin/env bash
# session-start.sh — SessionStart hook: inject the team dispatch/teardown policy
#   and reconcile teammates left behind by dead leads.
#   Always exits 0; policy injection must never block a session from starting.
#
#   Reconcile guard: reap-teammates.sh --dead-leads-only --yes runs only when
#   $REAP_SESSIONS_DIR (default ~/.claude/sessions) shows at least one live
#   lead process. A readable-but-empty ledger is a legitimate "no live leads
#   exist" verdict for the reaper's own oracle -- but during a startup race,
#   before THIS session has written its own ledger entry, an unguarded
#   reconcile could read that same emptiness and conclude every teammate on
#   the machine is an orphan. The guard fails closed: no evidence of a live
#   lead means no reconcile on this launch, which costs nothing -- the next
#   launch tries again.
set -uo pipefail

cat >/dev/null 2>&1 || true   # drain the payload; we do not need it

# self_is_teammate — true iff THIS hook is firing inside a teammate's own
# process tree, not a lead's. Teammates are launched with --agent-id on
# their own `claude` command line; a hook invoked from within a teammate
# session is a descendant of that process. Empirically (measured on macOS,
# 2026-09-18) a SessionStart hook's command string needs shell expansion
# (${HOME}) so it always runs via `sh -c "<command>"`, and that shell forks
# a fresh bash to interpret this script's shebang rather than exec'ing in
# place -- so the teammate's own process is the *grandparent* of this
# script, not $PPID directly. Walking a few hops instead of checking one
# fixed depth avoids re-coupling this check to that exact nesting, which is
# an artifact of how the current Claude Code build spawns hook commands and
# could change across a version bump.
#
# $TEAM_DISPATCH_SELF_PS overrides only the per-pid argv lookup, for tests.
# The pid -> ppid links themselves always come from the real `ps`: faking
# what one process's argv looks like is a reasonable thing for a test to
# need, faking which processes are whose ancestor is not, and the blast
# radius of getting this particular check wrong (an extra reconcile sweep,
# or one skipped policy injection) is low enough that it doesn't need the
# non-mockable hardening reap-teammates.sh's self-protection walk has.
#
# -ww: same truncation class reap-teammates.sh's REAP_PS was fixed for
# (Task 8). Without it, GNU procps can cut this ancestor's command line
# short before --agent-id ever appears -- self_is_teammate then reports
# false for a real teammate, and every teammate's own SessionStart fires
# the machine-wide --dead-leads-only sweep and injects the lead policy.
# Fail-open (never a false kill), but it silently reopens the exact
# candidate-selection gap this task exists to close.
TEAM_DISPATCH_SELF_PS="${TEAM_DISPATCH_SELF_PS:-ps -ww -o command=}"

# Ancestry walk: keep in sync with dispatch-nudge.sh, team-teardown's
# spawn-gate.sh and team-state.sh's _TS_AWK_PARSE anchor (claude prefix,
# claude-code/, or a native-installer argv[0] .../claude/versions/<ver>).
self_is_teammate() {
  local pid="${PPID:-}" hops=0 cmd next bin reason pre
  while [ -n "$pid" ] && [ "$pid" != "1" ] && [ "$hops" -lt 8 ]; do
    cmd="$($TEAM_DISPATCH_SELF_PS -p "$pid" 2>/dev/null)" || cmd=""
    case "$cmd" in
      *--agent-id*)
        # Anchor on the claude binary, same guard reap-teammates.sh's
        # list_candidates and roster-line.sh's awk both apply: a bare
        # `--agent-id` substring match on ANY ancestor's command line --
        # with no check on which binary is running it -- would
        # false-positive on any process that happens to echo, grep for, or
        # otherwise carry that exact string (a shell wrapper, a decoy).
        # $cmd here is the full command line, so its first
        # whitespace-delimited token is nominally the executable path.
        bin="${cmd%% *}"
        reason=""
        case "$bin" in
          claude|*/claude) reason="binary=$bin" ;;
          # Native installer: argv[0] is .../claude/versions/<version>, the
          # version being one non-empty path segment.
          */claude/versions/|*/claude/versions/*/*) ;;
          */claude/versions/*) reason="binary=$bin (native installer)" ;;
        esac
        if [ -z "$reason" ]; then
          # The binary anchor can miss a real teammate two ways: a space in
          # the install path (e.g. "/Applications/Claude Code/claude")
          # splits argv[0] into just "/Applications/Claude", or argv[0] is
          # an interpreter, not the binary (an npm/node install runs
          # "node .../cli.js --agent-id ..."). A flag-shape fallback
          # (requiring --agent-name/--team-name alongside --agent-id) was
          # tried and rejected: it is trivially defeated by anything that
          # merely QUOTES a teammate's argv while inspecting it -- e.g.
          # "grep -- --agent-id victim@session-x --agent-name victim", or
          # "/bin/zsh -c 'grep --agent-id ... --agent-name ...'" (the exact
          # shape Claude Code's own Bash tool spawns) -- both carry both
          # flags and would false-positive as "self". See
          # reap-teammates.sh's list_candidates for the full rationale.
          #
          # Anchor on the text BEFORE the matched token instead: a genuine
          # teammate's own invocation always has a claude reference
          # immediately preceding --agent-id (the binary itself, or
          # ".../claude-code/cli.js" for a node install -- the native
          # installer's .../claude/versions/<version> argv[0] is handled by
          # the binary case above); a process merely
          # quoting/inspecting that token puts the inspecting tool's own
          # name there instead, with any claude path -- if present at all
          # -- appearing only AFTER the quoted token, which this prefix
          # check never looks at.
          pre="${cmd%%--agent-id*}"
          case "$pre" in
            "claude "*|*"/claude "*|*"claude-code/"*) reason="prefix-anchor, non-claude bin=$bin" ;;
          esac
        fi
        if [ -n "$reason" ]; then
          printf 'session-start: self_is_teammate matched --agent-id on ancestor pid %s (%s); skipping reconcile and policy injection\n' "$pid" "$reason" >&2
          return 0
        fi
        ;;
    esac
    next="$(ps -o ppid= -p "$pid" 2>/dev/null)" || next=""
    next="${next// /}"
    [ -n "$next" ] || break
    pid="$next"
    hops=$((hops + 1))
  done
  return 1
}

# A teammate firing its own SessionStart (e.g. on /clear or /compact inside
# a teammate) must never run the machine-wide reconcile sweep -- every
# teammate a lead dispatches would otherwise trigger a concurrent
# --dead-leads-only pass over the WHOLE process table, and the harness
# blocks teammate-to-teammate spawning anyway, so the dispatch-policy
# context is wasted tokens for an agent that can't act on it.
if self_is_teammate; then
  printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":""}}\n'
  exit 0
fi

# guard_live_lead — true iff $REAP_SESSIONS_DIR contains at least one *.json
# ledger entry whose .pid is a live, non-zombie process. Any ambiguity
# (missing jq, missing/unreadable dir, unparseable entry, dead or zombie
# process) is "no evidence of a live lead" and returns false: fail closed.
guard_live_lead() {
  local dir="${REAP_SESSIONS_DIR:-$HOME/.claude/sessions}"
  command -v jq >/dev/null 2>&1 || return 1
  [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 1
  local f pid state
  shopt -s nullglob
  local files=("$dir"/*.json)
  shopt -u nullglob
  for f in ${files[@]+"${files[@]}"}; do
    pid="$(jq -r '.pid // empty' "$f" 2>/dev/null)" || continue
    [ -n "$pid" ] || continue
    kill -0 "$pid" 2>/dev/null || continue
    state="$(ps -o state= -p "$pid" 2>/dev/null)" || continue
    case "$state" in Z*) continue ;; esac
    return 0
  done
  return 1
}

REAPER="${REAPER:-${HOME}/.claude/skills/team-teardown/scripts/reap-teammates.sh}"
if [ -z "${TEAM_DISPATCH_NO_RECONCILE:-}" ] && [ -x "$REAPER" ] && guard_live_lead; then
  "$REAPER" --dead-leads-only --yes >/dev/null 2>&1 || true
fi

# Built without jq: the policy text is a fixed literal we control, so the
# JSON is assembled with printf rather than a jq filter -- this hook keeps
# emitting its (only) real function, the policy injection, even when jq is
# absent from a hook's minimal PATH. The literal \n below is the two-
# character JSON escape sequence, decoded back into a real newline by any
# JSON-aware reader (including jq -r), not a shell-interpreted newline.
POLICY='Agent teams: when a request has two or more parts that can proceed independently -- investigations, reviews, audits, comparisons, verification, or reading across several files -- invoke the team-dispatch skill and spawn the lanes as named teammates (Agent with name) in ONE message without waiting for permission; use unnamed subagents only for one-shot lookups whose answer is all you need. Before starting, state Lanes: ... or Inline: <reason>. Do not fan out for single-file edits, sequential steps, or anything needing approval midway.\nBefore spawning, reuse idle teammates that fit (same directory and type) and reap the rest — the spawn gate will stop you if you forget. Teammates stay alive between batches so they can be reused.'

printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$POLICY"
exit 0
