#!/usr/bin/env bash
# team-state.sh — sourced library: which teammates belong to this session, and
#   what state is each in. The single definition of "a live teammate" shared by
#   roster-line.sh, reap-teammates.sh --idle and spawn-gate.sh. This project
#   already shipped one roster/reaper divergence; one copy of this logic is how
#   that stays fixed.
#
#   Reads REAP_PS, REAP_TMUX, TEAM_STATE_TEAMS_DIR. Defines functions only.

REAP_PS="${REAP_PS:-ps -eww -o pid=,command=}"
REAP_TMUX="${REAP_TMUX:-tmux}"
TEAM_STATE_TEAMS_DIR="${TEAM_STATE_TEAMS_DIR:-$HOME/.claude/teams}"

# Anchor: a genuine teammate has a claude reference BEFORE --agent-id (the
# binary, a path ending /claude, or .../claude-code/cli.js), or its argv[0]
# is a native-installer version file, .../claude/versions/<version> (one
# path segment; tested on argv[0] only, never on later args). A process
# merely quoting the token puts its own tool name there instead. See list_candidates
# in reap-teammates.sh for the adversarial fixture table.
# Keep this anchor in sync with reap-teammates.sh's list_candidates and the
# shell ancestry walks in spawn-gate.sh,
# ../../team-dispatch/scripts/dispatch-nudge.sh and session-start.sh -- all
# accept the same forms, including the native .../claude/versions/<ver>.
_TS_AWK_PARSE='
  function ts_parse(line,   pre, tok, i) {
    if (!match(line, /--agent-id [^ ]+@session-[0-9a-f][0-9a-f]*/)) return 0
    pre = substr(line, 1, RSTART - 1)
    tok = substr(line, RSTART + 11, RLENGTH - 11)
    split(line, f, " ")
    if (f[2] !~ /(^|\/)claude$/ && f[2] !~ /\/claude\/versions\/[^\/ ]+$/ && pre !~ /(^|\/)claude / && pre !~ /claude-code\//) return 0
    i = index(tok, "@session-")
    P_NAME = substr(tok, 1, i - 1); P_TEAM = substr(tok, i + 9); P_PSID = ""
    if (match(line, /--parent-session-id [0-9a-fA-F-]+/)) P_PSID = substr(line, RSTART + 20, RLENGTH - 20)
    return 1
  }'

# ts_scan — name<TAB>teamid<TAB>psid per anchored teammate process. psid LAST.
ts_scan() {
  $REAP_PS 2>/dev/null | awk "$_TS_AWK_PARSE"'
    { if (ts_parse($0)) printf "%s\t%s\t%s\n", P_NAME, P_TEAM, P_PSID }' || true
}

# ts_resolve_team_dir <sid8> — the team dir for this session, or nothing.
# Order: (1) the team of a live teammate whose --parent-session-id starts with
# sid8; (2) session-<sid8>; (3) the team of a dead pane with that parent.
# Live teammates come first because a resumed session gets a new team while
# its pre-resume session-<sid8> dir survives with only dead members — checking
# that dir first hid every live teammate from the reaper, gate and roster.
ts_resolve_team_dir() {
  local sid8="$1" t=""
  [ -n "$sid8" ] || return 0
  t="$(ts_scan | awk -F'\t' -v s="$sid8" 'length($3) >= length(s) && substr($3,1,length(s)) == s { print $2; exit }')" || t=""
  if [ -n "$t" ] && [ -d "$TEAM_STATE_TEAMS_DIR/session-$t" ]; then
    printf '%s\n' "$TEAM_STATE_TEAMS_DIR/session-$t"; return 0
  fi
  t=""
  if [ -d "$TEAM_STATE_TEAMS_DIR/session-$sid8" ]; then
    printf '%s\n' "$TEAM_STATE_TEAMS_DIR/session-$sid8"; return 0
  fi
  if [ -z "$t" ] && command -v "${REAP_TMUX%% *}" >/dev/null 2>&1; then
    t="$($REAP_TMUX list-panes -a -F '#{pane_dead}	#{pane_start_command}' 2>/dev/null \
      | awk -F'\t' -v s="$sid8" "$_TS_AWK_PARSE"'
          $1 != "1" { next }
          { if (ts_parse(substr($0, length($1) + 2)) && length(P_PSID) >= length(s) && substr(P_PSID,1,length(s)) == s) { print P_TEAM; exit } }')" || t=""
  fi
  [ -n "$t" ] && [ -d "$TEAM_STATE_TEAMS_DIR/session-$t" ] && printf '%s\n' "$TEAM_STATE_TEAMS_DIR/session-$t"
  return 0
}

# ts_live_names_for_team <teamid> — live teammate names, one per line.
ts_live_names_for_team() {
  ts_scan | awk -F'\t' -v t="$1" '$2 == t { print $1 }'
}

# ts_classify <team_dir> — name<TAB>agentType<TAB>cwd<TAB>state, lead excluded.
# Note: when .leadAgentId is absent, the agentId signal is a no-op; agentType
# and name still exclude the lead.
ts_classify() {
  local dir="$1" teamid live mname mtype mcwd mactive is_live state
  [ -f "$dir/config.json" ] && command -v jq >/dev/null 2>&1 || return 0
  teamid="${dir##*/session-}"
  live="$(ts_live_names_for_team "$teamid")" || live=""
  while IFS="$(printf '\t')" read -r mname mtype mcwd mactive; do
    [ -n "$mname" ] || continue
    is_live=0
    case "
$live
" in *"
$mname
"*) is_live=1 ;; esac
    case "$mactive:$is_live" in
      true:1)  state=working ;;
      false:1) state=idle ;;
      null:1)  state=working ;;
      true:0)  state=died-midwork ;;
      false:0) state=finished ;;
      *)       state=never-started ;;
    esac
    printf '%s\t%s\t%s\t%s\n' "$mname" "$mtype" "$mcwd" "$state"
  done <<< "$(jq -r '
    .leadAgentId as $lead
    | .members[]?
    | select(.agentType != "team-lead" and .name != "team-lead" and .agentId != $lead)
    | [.name, (.agentType // "-"), (.cwd // "-"), (.isActive|tostring)] | @tsv
  ' "$dir/config.json" 2>/dev/null)"
}
