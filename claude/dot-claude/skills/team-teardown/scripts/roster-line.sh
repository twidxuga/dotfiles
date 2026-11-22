#!/usr/bin/env bash
# roster-line.sh — UserPromptSubmit hook: name this session's live teammates,
#   and separately flag any that are dead but still listed as this session's
#   responsibility (a lead otherwise waits on them forever, in silence).
#   Reads a hook payload on stdin, emits up to two lines of additionalContext
#   (live roster, dead-teammate flag), or nothing when there is nothing to
#   say. Always exits 0: a roster reminder must never break a prompt.
#   Degrades silently (no output, still exit 0) if jq is missing or the
#   payload is not valid JSON — there is no safe way to name teammates
#   without jq, and staying quiet is the safe direction, not an error.
set -uo pipefail

# -ww: see reap-teammates.sh for why this is load-bearing, not cosmetic --
# without it GNU procps truncates the command column and --parent-session-id
# (or even --agent-id itself, at a narrow enough terminal) is cut off.
REAP_PS="${REAP_PS:-ps -eww -o pid=,command=}"
# Injectable so no test ever touches the real tmux server. Only consulted as
# a last-resort team-dir discovery path (iii below), and only when tmux is
# present and a server is running -- absence degrades silently.
REAP_TMUX="${REAP_TMUX:-tmux}"
# Base directory for team configs. A dedicated var, deliberately not named
# after reap-teammates.sh's old REAP_TEAMS_DIR: that one was declared there
# but read by nothing, and has since been deleted (2026-09-21) -- reusing
# its name here would have resurrected exactly the confusion that led to
# dropping it. This is a genuinely new, read-only consumer of team configs.
ROSTER_TEAMS_DIR="${ROSTER_TEAMS_DIR:-$HOME/.claude/teams}"

TEAM_STATE_TEAMS_DIR="$ROSTER_TEAMS_DIR"
. "$(cd "$(dirname "$0")" && pwd)/team-state.sh"

payload="$(cat 2>/dev/null || true)"

sid8=""
if command -v jq >/dev/null 2>&1; then
  sid8="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null | cut -c1-8)" || true
fi
[ -n "$sid8" ] || exit 0

# Same match shape as reap-teammates.sh's list_candidates -- and the SAME
# two-arm join reap-teammates.sh uses to decide "is this my teammate":
# team id (from --agent-id ...@session-<sid8>) OR --parent-session-id,
# either one a prefix match against this session's 8-hex id. Before this
# fix the roster matched team id only, so a lead resumed via `claude
# --resume` (new session id, stale team id baked into --agent-id at team
# creation) was told it had NO live teammates while its own SessionEnd hook
# would go on to terminate them -- the roster and the reaper disagreeing
# about what a teammate is. No interval expressions ({8}) — bash 3.2 / BSD
# awk portability, matching the reaper's own convention.
#
# $2 must also be a `claude` binary (bare "claude" or a path ending
# "/claude"), the same guard list_candidates applies in reap-teammates.sh.
# Without it, a decoy process whose command line happens to contain the
# exact substring "--agent-id <name>@session-<sid8>" would be named in the
# roster as a live teammate that the reaper's own candidate list would never
# select -- the roster and the reaper disagreeing about what a teammate is,
# in the opposite direction from the fix above.
#
# That anchor can miss a genuine teammate two ways: a space in the install
# path (e.g. "/Applications/Claude Code/claude") splits $2 to just
# "/Applications/Claude", or argv[0] is an interpreter, not the binary (an
# npm/node install runs "node .../cli.js --agent-id ..."). A flag-shape
# fallback (requiring --agent-name/--team-name alongside --agent-id) was
# tried and rejected: it is trivially defeated by anything that merely
# QUOTES a teammate's argv while inspecting it -- "grep -- --agent-id
# victim@session-x --agent-name victim" and similar all carry both flags
# and would be named in the roster as a live teammate. See
# reap-teammates.sh's list_candidates for the full rejection rationale and
# the adversarial fixture table.
#
# Anchor on the TEXT BEFORE the matched token instead: a genuine teammate's
# own invocation always has a claude reference immediately preceding
# --agent-id (the binary itself, or ".../claude-code/cli.js" for a node
# install), or argv[0] is a native-installer version file
# (.../claude/versions/<version>); a process merely quoting/inspecting that
# token puts the inspecting tool's own name there instead, with any claude
# path -- if present at all -- appearing only AFTER the quoted token, which
# this prefix check never looks at. The anchor itself lives in
# team-state.sh's _TS_AWK_PARSE.
names="$(ts_scan | awk -F'\t' -v s="$sid8" '
  (substr($2,1,length(s)) == s) || (substr($3,1,length(s)) == s) { printf "%s%s", (n++ ? ", " : ""), $1 }')" || true


# ---- Dead-teammate reporting (Bug 2, 2026-09-21) --------------------------
#
# The team config in ~/.claude/teams/session-<team-id>/config.json is
# append-only in practice: members are added on spawn and never removed. Its
# per-member `isActive` field discriminates three cases cleanly once cross-
# checked against whether the process is actually still alive:
#   isActive=false,  process dead  -> finished normally, stay silent (noise)
#   isActive=null,   process dead  -> NEVER STARTED (spawn failure)
#   isActive=true,   process dead  -> DIED MID-WORK (killed or crashed)
#   process alive -> split by ts_classify into Working (isActive true/null)
#                    and Idle, reusable (isActive false); see "Live roster" below
# A lead polling `names` alone for "is anything still outstanding" gets
# silence forever for the first two dead cases -- it isn't in $names (not
# alive), and nothing else ever speaks up. This section is that "something
# else."
#
# Finding the right team config from a RESUMED session is not direct: the
# team dir keeps the ORIGINAL session id, and no field in config.json links
# it to a resumed lead's new session id. The link exists only in live
# process argv (--agent-id + --parent-session-id) or, once a teammate's pane
# has died, in that pane's pane_start_command (see reap-teammates.sh's
# cleanup_panes for why the pane's record can outlive the process). Three
# tries, in order, first hit wins:
TEAM_DIR="$(ts_resolve_team_dir "$sid8")" || true

# ---- Live roster: working vs idle (Task 5, 2026-09-28) --------------------
# Teardown moved from "when a lane finishes" to "at the next spawn": the lead
# reuses idle teammates (same cwd + agentType) and reaps the rest just before
# spawning. So the live line no longer says "tear them down"; it splits the
# live teammates by state and gives each idle one the two fields the reuse
# match needs. A live name that ts_classify does not report (no team dir
# resolved, or a member not yet written to config.json) stays under Working:
# -- never silently dropped, and never offered as reusable on no evidence.
dead_line=""
working=""
idle=""
classified=""
if [ -n "$TEAM_DIR" ] && [ -f "$TEAM_DIR/config.json" ] && command -v jq >/dev/null 2>&1; then
  never_started=""
  died_midwork=""
  while IFS="$(printf '\t')" read -r mname mtype mcwd mstate; do
    [ -n "$mname" ] || continue
    case "$mstate" in
      never-started) never_started="${never_started:+$never_started, }$mname" ;;
      died-midwork)  died_midwork="${died_midwork:+$died_midwork, }$mname" ;;
      working)       working="${working:+$working, }$mname"; classified="$classified
$mname" ;;
      idle)          idle="${idle:+$idle, }$mname ($mtype, $mcwd)"; classified="$classified
$mname" ;;
      *) : ;;   # finished -- never mentioned here
    esac
  done <<< "$(ts_classify "$TEAM_DIR")"

  if [ -n "$never_started" ] || [ -n "$died_midwork" ]; then
    dead_line="Dead teammates this session:"
    [ -n "$never_started" ] && dead_line="$dead_line never started (spawn failure), re-spawn: ${never_started}."
    [ -n "$died_midwork" ] && dead_line="$dead_line died mid-work, stop waiting: ${died_midwork}."
  fi
fi

# Live names the classifier did not account for -> Working (the fallback).
if [ -n "$names" ]; then
  old_ifs="$IFS"; IFS=','; set -f   # no glob expansion of names
  for n in $names; do
    n="${n# }"
    [ -n "$n" ] || continue
    case "$classified
" in *"
$n
"*) continue ;; esac
    working="${working:+$working, }$n"
  done
  IFS="$old_ifs"; set +f
fi

live_line=""
[ -n "$working" ] && live_line="Working: ${working}."
[ -n "$idle" ] && live_line="${live_line:+$live_line }Idle, reusable: ${idle}."

if [ -z "$live_line" ] && [ -z "$dead_line" ]; then
  exit 0
fi

if [ -n "$live_line" ] && [ -n "$dead_line" ]; then
  ctx="$(printf '%s\n%s' "$live_line" "$dead_line")"
elif [ -n "$live_line" ]; then
  ctx="$live_line"
else
  ctx="$dead_line"
fi

jq -cn --arg ctx "$ctx" \
  '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$ctx}}' || true

exit 0
