#!/usr/bin/env bash
# reap-teammates.sh — deterministically retire Claude Code agent-team teammates.
#   usage: reap-teammates.sh [--session <sid8>] [--from-hook] [--dead-leads-only]
#                            [--yes] [--force] [--json]
#          reap-teammates.sh --idle [--keep name1,name2] [--yes] [--json]
#   Dry-run unless --yes. Order is process-then-pane: a teammate's process is
#   killed and confirmed gone FIRST; only then is its dead tmux pane (if any)
#   removed. Claude Code sets remain-on-exit=failed on teammate panes, so a
#   pane does NOT close on its own when its process exits non-zero (our first
#   signal is SIGTERM, exit 143) -- killing the pane before the process is
#   confirmed gone would strand the process with no pane, worse than the leak.
#   --force skips the grace period entirely (TERM, then immediate SIGKILL);
#   it does NOT imply --yes.
#   --idle scopes to the running session's idle teammates (via
#   CLAUDE_CODE_SESSION_ID and team-state.sh) and prints a reuse menu of
#   "IDLE <name> type=<agentType> cwd=<cwd>" ahead of the normal table.
#   --keep <names> (comma-separated) spares those idle teammates from
#   reaping; a working teammate is never reaped regardless of --keep.
#   --idle is mutually exclusive with --session, --dead-leads-only and
#   --from-hook. On --yes, --idle always records a reconcile marker at
#   $TEAM_RECONCILE_DIR/<CLAUDE_CODE_SESSION_ID> (even when nothing was
#   idle) and prunes sibling markers older than 24h.
#   exit: 0 ok · 64 bad args · 69 no session id · 70 survivor after SIGKILL
set -euo pipefail

# -ww (not -w or bare -o) is load-bearing: GNU procps truncates the command
# column to $COLUMNS by default, cutting off --parent-session-id on any argv
# past ~80 chars -- lead_alive then sees no parent id at all and reports
# UNKNOWABLE for every candidate, so the orphan sweep silently never reaps
# anything. -ww is a no-op on macOS/BSD ps (verified byte-identical output
# with and without it), so this is unconditional, not a platform branch.
REAP_PS="${REAP_PS:-ps -eww -o pid=,command=}"
REAP_SESSIONS_DIR="${REAP_SESSIONS_DIR:-$HOME/.claude/sessions}"
REAP_GRACE="${REAP_GRACE:-3}"
REAP_SIGNAL="${REAP_SIGNAL:-kill}"
# Invoked as "$REAP_SIGNAL_TREE -TERM|-KILL -P <pid>" (pkill's "signal the
# children of" form). This reaches direct children only, not the full
# descendant subtree -- a grandchild process is untouched unless it is also
# independently a candidate.
REAP_SIGNAL_TREE="${REAP_SIGNAL_TREE:-pkill}"
REAP_ALIVE="${REAP_ALIVE:-kill -0}"
# Pane cleanup (Bug 1, 2026-09-21): injectable so no test ever touches a real
# tmux server. Pane KILLS happen only when --yes actually kills something. A
# dry run never modifies tmux, but an --idle run (dry or not) may call the
# read-only "tmux list-panes -a" via ts_resolve_team_dir's dead-pane fallback
# (team-state.sh) when no team dir or live process resolves the session.
REAP_TMUX="${REAP_TMUX:-tmux}"
TEAM_TEARDOWN_LOG="${TEAM_TEARDOWN_LOG:-$HOME/.claude/logs/team-teardown.log}"
TEAM_STATE_TEAMS_DIR="${TEAM_STATE_TEAMS_DIR:-$HOME/.claude/teams}"
# Resolve our own directory without shelling out to `dirname` -- this line
# runs unconditionally (not gated on --idle), so it must survive the same
# minimal-PATH fixtures the rest of this script already tolerates (T10:
# jq absent from PATH). ${0%/*} is a bash parameter expansion, not an
# external command; `cd`/`pwd` below are shell builtins.
case "$0" in
  */*) _reap_self_dir="${0%/*}" ;;
  *)   _reap_self_dir="." ;;
esac
# shellcheck source=./team-state.sh
. "$(cd "$_reap_self_dir" && pwd)/team-state.sh"
unset _reap_self_dir
TEAM_RECONCILE_DIR="${TEAM_RECONCILE_DIR:-$HOME/.claude/state/team-reconcile}"

die() { printf '%s\n' "$*" >&2; exit 64; }

# A non-numeric grace would collapse `[ waited -lt GRACE ]` to a false test
# under set -e (a `while` condition is set -e-exempt, so this fails quietly)
# and jump straight to SIGKILL -- the unsafe direction for "escalate, don't
# jump". Validate eagerly so a bad env var is a bad argument, not a shortcut.
case "$REAP_GRACE" in
  ''|*[!0-9]*) die "REAP_GRACE must be a non-negative integer (got: $REAP_GRACE)" ;;
esac

# $REAP_SIGNAL_TREE's command may be absent under a hook's minimal PATH (the
# same scenario T10 covers for jq). Detect it once, up front, and degrade
# explicitly and visibly -- an unconditional `|| true` on every pid would
# otherwise eat a "command not found" silently for the whole run.
TREE_CMD="${REAP_SIGNAL_TREE%% *}"
TREE_AVAILABLE=1
if ! command -v "$TREE_CMD" >/dev/null 2>&1; then
  TREE_AVAILABLE=0
  printf "reap-teammates: '%s' not found on PATH; degrading to direct-process signaling only (a killed process's children are not separately signaled and become orphans)\\n" "$TREE_CMD" >&2
fi

SESSION=""; FROM_HOOK=0; DEAD_ONLY=0; DO_KILL=0; FORCE=0; AS_JSON=0
IDLE=0; KEEP=""

# valid_sid8 <value> — true iff value is exactly 8 lowercase hex characters.
# No awk/regex interval expressions ({8}); this is the portable BSD-safe form.
valid_sid8() {
  case "$1" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;;
    *) return 1 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --session)         SESSION="${2:-}"; [ -n "$SESSION" ] || die "--session needs a value"
                        valid_sid8 "$SESSION" || die "--session must be 8 hex characters (got: $SESSION)"
                        shift 2 ;;
    --from-hook)       FROM_HOOK=1; shift ;;
    --dead-leads-only) DEAD_ONLY=1; shift ;;
    --yes)             DO_KILL=1; shift ;;
    --force)           FORCE=1; shift ;;
    --json)            AS_JSON=1; shift ;;
    --idle)            IDLE=1; shift ;;
    --keep)            KEEP="${2:-}"; [ -n "$KEEP" ] || die "--keep needs a comma-separated list of names"
                        # A flag here means the list was omitted ("--keep --yes"):
                        # swallowing it would run dry, write no marker, and leave
                        # the spawn gate refusing again.
                        case "$KEEP" in -*) die "--keep needs a comma-separated list of teammate names" ;; esac
                        shift 2 ;;
    -h|--help)         sed -n '2,23p' "$0"; exit 0 ;;
    *)                 die "unknown argument: $1" ;;
  esac
done

# Two flag combinations carry kill power and must never silently let one
# side win over the other:
#   --dead-leads-only ignores --session entirely, so combining them would
#     silently turn a caller's scoped request into a machine-wide sweep.
#   --from-hook unconditionally overwrites SESSION below with whatever the
#     hook payload carries, so combining it with an explicitly-typed,
#     explicitly-validated --session would silently discard that validation.
# Both are therefore bad arguments, not "last flag wins."
if [ "$DEAD_ONLY" -eq 1 ] && [ -n "$SESSION" ]; then
  die "--dead-leads-only and --session are mutually exclusive: --dead-leads-only ignores --session and sweeps every session, which would silently override the scope you asked for"
fi
if [ "$FROM_HOOK" -eq 1 ] && [ -n "$SESSION" ]; then
  die "--from-hook and --session are mutually exclusive: --from-hook overwrites --session with the hook payload's session id, which would silently discard the value you explicitly passed"
fi
if [ "$IDLE" -eq 1 ] && { [ -n "$SESSION" ] || [ "$DEAD_ONLY" -eq 1 ] || [ "$FROM_HOOK" -eq 1 ]; }; then
  die "--idle is mutually exclusive with --session, --dead-leads-only and --from-hook: it scopes itself to the running session via CLAUDE_CODE_SESSION_ID"
fi
if [ -n "$KEEP" ] && [ "$IDLE" -eq 0 ]; then
  die "--keep only applies with --idle"
fi

# --force means "skip the grace period, go straight to SIGKILL after TERM";
# it is independent of --yes and never implies it.
EFFECTIVE_GRACE="$REAP_GRACE"
[ "$FORCE" -eq 1 ] && EFFECTIVE_GRACE=0

if [ "$FROM_HOOK" -eq 1 ]; then
  payload="$(cat || true)"
  SESSION="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null | cut -c1-8)" || true
  # A malformed/short/non-hex payload session id is unresolvable, not a bad
  # argument: fall through to the exit-69 check below, not exit 64.
  valid_sid8 "$SESSION" || SESSION=""
fi

# --idle scopes itself to the running session's own idle teammates via
# CLAUDE_CODE_SESSION_ID -- no --session/--from-hook fallback (mutually
# exclusive with both above). Absent or malformed, exit 69 immediately:
# no fallback guess at which session's teammates to touch.
IDLE_NAMES=""
IDLE_MENU=""
if [ "$IDLE" -eq 1 ]; then
  SESSION="$(printf '%s' "${CLAUDE_CODE_SESSION_ID:-}" | cut -c1-8)"
  valid_sid8 "$SESSION" || SESSION=""
  [ -n "$SESSION" ] || exit 69
  idle_dir="$(ts_resolve_team_dir "$SESSION")" || idle_dir=""
  if [ -n "$idle_dir" ]; then
    IDLE_MENU="$(ts_classify "$idle_dir" | awk -F'\t' '$4 == "idle"')" || IDLE_MENU=""
  else
    IDLE_MENU=""
  fi
  keep_list=" $(printf '%s' "$KEEP" | tr ',' ' ') "
  while IFS="$(printf '\t')" read -r n t c s; do
    [ -n "$n" ] || continue
    case "$keep_list" in *" $n "*) continue ;; esac
    IDLE_NAMES="$IDLE_NAMES $n "
  done <<< "$IDLE_MENU"
  for k in $(printf '%s' "$KEEP" | tr ',' ' '); do
    printf '%s\n' "$IDLE_MENU" | awk -F'\t' -v k="$k" '$1==k{f=1} END{exit !f}' \
      || printf 'reap-teammates: --keep %s: not an idle teammate of this session (ignored)\n' "$k" >&2
  done
fi

[ "$DEAD_ONLY" -eq 1 ] || [ -n "$SESSION" ] || exit 69

# Emit "pid<TAB>name<TAB>sid8<TAB>parent_session_id" for every native teammate process.
# parent_session_id MUST stay the last field: tab is an IFS whitespace character, so a
# `read` on this line collapses runs of tabs — an empty parent in a non-final position
# would silently shift every field after it.
#
# $2 must also be a `claude` binary (bare "claude" or a path ending "/claude").
# Without this, any process whose command line happens to contain the exact
# substring "--agent-id <name>@session-<hex>" becomes a kill candidate --
# e.g. a shell script that echoes or greps for that string, or a decoy. $2
# is the executable path in `ps -eww -o pid=,command=` output (the first
# whitespace-delimited token after the pid), the same field the ps-based
# fixtures throughout this file's tests already populate.
#
# That anchor can miss a genuine teammate two ways: a space in the install
# path (e.g. "/Applications/Claude Code/claude") splits $2 to just
# "/Applications/Claude", or argv[0] is an interpreter, not the binary (an
# npm/node install runs "node .../cli.js --agent-id ..."). A flag-shape
# fallback (requiring --agent-name/--team-name alongside --agent-id) was
# tried and rejected: it is trivially defeated by anything that merely
# QUOTES a teammate's argv while inspecting it -- "grep -- --agent-id
# victim@session-x --agent-name victim", "pkill -f ...", "/bin/zsh -c 'grep
# --agent-id ... --agent-name ...'" (the exact shape Claude Code's own Bash
# tool spawns) -- all carry both flags and would be selected as reapable
# teammates. That fires precisely when someone is debugging a runaway team,
# the worst possible moment, and a tool denylist doesn't fix it either: it's
# incomplete by construction (misses rg/fgrep/perl/python3/jq/fd/...) and
# trivially evaded by any "$2" that is an interpreter/shell rather than the
# inspecting tool itself.
#
# Anchor on the TEXT BEFORE the matched token instead: a genuine teammate's
# own invocation always has a claude reference immediately preceding
# --agent-id (the binary itself, or ".../claude-code/cli.js" for a node
# install); a process merely quoting/inspecting that token puts the
# inspecting tool's own name there instead, with any claude path -- if
# present at all -- appearing only AFTER the quoted token (as in
# "... ~/.claude"), which this prefix check never looks at. The native
# installer (~/.local/bin/claude -> .../claude/versions/<version>) runs the
# version file itself as argv[0], so $2 ending in /claude/versions/<one
# segment> is also accepted -- argv[0] only, so "zsh -c 'ls
# .../claude/versions/X --agent-id ...'" is still rejected. Keep in sync
# with team-state.sh's _TS_AWK_PARSE. No interval
# expressions ({8}) — BSD awk / mawk portability, matching this file's
# existing convention.
list_candidates() {
  $REAP_PS | awk '
    match($0, /--agent-id [^ ]+@session-[0-9a-f][0-9a-f]*/) {
      pre = substr($0, 1, RSTART - 1)
      if ($2 !~ /(^|\/)claude$/ && $2 !~ /\/claude\/versions\/[^\/ ]+$/ && pre !~ /(^|\/)claude / && pre !~ /claude-code\//) next
      tok = substr($0, RSTART + 11, RLENGTH - 11)
      i = index(tok, "@session-")
      parent = ""
      if (match($0, /--parent-session-id [0-9a-fA-F-]+/)) {
        parent = substr($0, RSTART + 20, RLENGTH - 20)
      }
      printf "%s\t%s\t%s\t%s\n", $1, substr(tok, 1, i - 1), substr(tok, i + 9), parent
    }'
}

# lead_alive <psid> — 0 (ALIVE) when a live lead is positively found, 1 (DEAD)
# when the ledger was fully read and none matched, 2 (UNKNOWABLE) when some
# ambiguity made the question impossible to answer. "Could not ask" is not
# "not there": both ALIVE and UNKNOWABLE must spare the teammate, but they
# are not the same claim about the machine, and collapsing them into one
# "spared-live-lead" outcome would have this tool assert a lead is alive
# when it has no idea. Every UNKNOWABLE branch also names the offending
# file/condition on stderr, so a single torn ledger entry that would
# otherwise silently spare every remaining candidate leaves a trace instead.
# Sparing happens on the FIRST bad file, never "continue" past it looking
# for a better one — a bad file earlier in the glob must not be papered over
# by a clean match later, since directory order is not meaningful here.
lead_alive() {
  local psid="$1" f sessid pid raw
  if [ -z "$psid" ]; then
    printf 'reap-teammates: candidate has no --parent-session-id; lead liveness is unknowable\n' >&2
    return 2
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'reap-teammates: jq not found on PATH; lead liveness is unknowable\n' >&2
    return 2
  fi
  if ! { [ -d "$REAP_SESSIONS_DIR" ] && [ -r "$REAP_SESSIONS_DIR" ] && [ -x "$REAP_SESSIONS_DIR" ]; }; then
    printf 'reap-teammates: %s missing, unreadable, or non-traversable; lead liveness is unknowable\n' "$REAP_SESSIONS_DIR" >&2
    return 2
  fi
  shopt -s nullglob
  local files=("$REAP_SESSIONS_DIR"/*.json)
  shopt -u nullglob
  for f in ${files[@]+"${files[@]}"}; do
    raw="$(jq -r '[.sessionId // "", .pid // ""] | @tsv' "$f" 2>/dev/null)" || {
      printf 'reap-teammates: %s is not valid JSON; lead liveness is unknowable\n' "$f" >&2
      return 2
    }
    sessid="${raw%%	*}"; pid="${raw##*	}"
    if [ -z "$sessid" ] || [ -z "$pid" ]; then
      printf 'reap-teammates: %s is missing pid or sessionId; lead liveness is unknowable\n' "$f" >&2
      return 2
    fi
    if [ "$sessid" = "$psid" ] && $REAP_ALIVE "$pid" 2>/dev/null; then
      # A zombie lead is not actually alive -- same treatment proc_alive
      # already gives teammates, for the same reason: kill -0 succeeds on a
      # zombie (it still holds a PID slot until its parent reaps it). Keep
      # scanning the rest of the ledger rather than returning here.
      case "$(ps -o state= -p "$pid" 2>/dev/null)" in
        Z*) : ;;
        *) return 0 ;;
      esac
    fi
  done
  return 1
}


# proc_alive <pid> — like $REAP_ALIVE, but a zombie never counts as alive.
# kill -0 succeeds on a zombie (it still holds a PID slot until its parent
# reaps it), which would otherwise report a genuinely-dead teammate as a
# `failed` survivor and drive a false exit 70.
proc_alive() {
  $REAP_ALIVE "$1" 2>/dev/null || return 1
  case "$(ps -o state= -p "$1" 2>/dev/null)" in
    Z*) return 1 ;;
  esac
  return 0
}

# pid_has_token <pid> <token> <snapshot> — true iff <snapshot> (a full
# $REAP_PS read taken by the caller) still shows this exact pid carrying
# "--agent-id <token>" on its command line. Bridges the gap between the ps
# read that built the candidate list and the signal issued seconds later: a
# pid can be recycled by the OS in that window, and a recycled pid must
# never be signalled as if it were still the original teammate. The
# snapshot is passed in rather than read here so a caller re-verifying N
# pids pays for one $REAP_PS read, not N.
pid_has_token() {
  local pid="$1" token="$2" snapshot="$3" line
  line="$(printf '%s\n' "$snapshot" | awk -v p="$pid" '$1==p{print; exit}')"
  case "$line" in *"--agent-id ${token}"*) return 0 ;; esac
  return 1
}

# reap_batch <pid|token ...> — escalate every candidate through ONE shared
# grace window instead of looping the full probe/TERM/wait/KILL sequence per
# pid: wall clock is EFFECTIVE_GRACE + one settle second total, independent
# of how many candidates are passed in. Each argument is "<pid>|<token>",
# where <token> is "<name>@session-<sid8>" (no spaces, so the pair survives
# unquoted word-splitting) -- the identity this pid was selected on.
# Re-verified via pid_has_token against a FRESH snapshot immediately before
# both TERM and KILL, so a pid the OS recycled to an unrelated process
# between candidate selection and either signal is never touched -- it is
# reported "recycled" instead, distinct from every other outcome, since it
# is neither a successful reap nor a failed one: we deliberately withheld
# the signal. Per-pid signal order otherwise still follows invariant 3:
# probe -> TERM children -> TERM -> wait (shared) -> re-probe -> KILL
# children -> KILL -> re-probe. Emits "<pid>\t<outcome>\n" per input pid,
# outcome one of reaped / failed / already-gone / recycled. bash 3.2: no
# arrays, so the "live" and "recorded" sets are space-delimited strings,
# always checked with `${var# }` before treating them as non-empty. Names
# and session ids are assumed never to contain '|', matching the rest of
# this script's field-delimiter assumptions (e.g. tab in list_candidates).
reap_batch() {
  local entry pid token live newlive waited=0 out="" recorded=" " snapshot killlive

  # `|| true` here is NOT preventing a set -e abort at this call site today:
  # reap_batch's only caller invokes it as "batch_out=$(reap_batch ...)",
  # and bash's default (non-inherit_errexit) command-substitution semantics
  # already suspend errexit for that subshell's duration -- so a bare
  # "snapshot=$($REAP_PS)" without this guard would not abort the script
  # here either (verified A/B: identical behavior with the guard removed).
  # Kept anyway as a defensive no-op: correct and harmless if a future
  # caller ever invokes reap_batch outside a command substitution, or if
  # `shopt -s inherit_errexit` is ever set. Either way, a failed $REAP_PS
  # degrades this call to an empty snapshot, which fails every
  # pid_has_token lookup closed to "recycled" (signal withheld) -- the same
  # safe direction already used for a genuinely recycled pid.
  snapshot="$($REAP_PS 2>/dev/null)" || true
  live=""
  for entry in "$@"; do
    pid="${entry%%|*}"; token="${entry#*|}"
    if proc_alive "$pid" && pid_has_token "$pid" "$token" "$snapshot"; then
      if [ "$TREE_AVAILABLE" -eq 1 ]; then
        $REAP_SIGNAL_TREE -TERM -P "$pid" 2>/dev/null || true
      fi
      $REAP_SIGNAL -TERM "$pid" 2>/dev/null || true
      live="$live $entry"
    elif proc_alive "$pid"; then
      out="${out}${pid}	recycled
"
      recorded="$recorded$pid "
    else
      out="${out}${pid}	already-gone
"
      recorded="$recorded$pid "
    fi
  done

  # Immediate re-probe before any sleep: a fast-dying process should never
  # burn a full grace second just to be noticed (mirrors the single-pid
  # sequence's check-before-first-sleep). Liveness only here, not identity
  # -- re-matched again right before KILL below.
  newlive=""
  for entry in $live; do
    pid="${entry%%|*}"
    proc_alive "$pid" && newlive="$newlive $entry"
  done
  live="$newlive"

  while [ -n "${live# }" ] && [ "$waited" -lt "$EFFECTIVE_GRACE" ]; do
    sleep 1; waited=$((waited + 1))
    newlive=""
    for entry in $live; do
      pid="${entry%%|*}"
      proc_alive "$pid" && newlive="$newlive $entry"
    done
    live="$newlive"
  done

  if [ -n "${live# }" ]; then
    snapshot="$($REAP_PS 2>/dev/null)" || true   # fresh read, never the one from above; `|| true` is a defensive no-op here too, see the comment on this function's first snapshot read
    killlive=""
    for entry in $live; do
      pid="${entry%%|*}"; token="${entry#*|}"
      if pid_has_token "$pid" "$token" "$snapshot"; then
        killlive="$killlive $entry"
      else
        out="${out}${pid}	recycled
"
        recorded="$recorded$pid "
      fi
    done
    for entry in $killlive; do
      pid="${entry%%|*}"
      if [ "$TREE_AVAILABLE" -eq 1 ]; then
        $REAP_SIGNAL_TREE -KILL -P "$pid" 2>/dev/null || true
      fi
      $REAP_SIGNAL -KILL "$pid" 2>/dev/null || true
    done
    sleep 1
    for entry in $killlive; do
      pid="${entry%%|*}"
      if proc_alive "$pid"; then
        out="${out}${pid}	failed
"
      else
        out="${out}${pid}	reaped
"
      fi
      recorded="$recorded$pid "
    done
  fi

  # Any input pid not yet recorded died on its own during the grace wait.
  for entry in "$@"; do
    pid="${entry%%|*}"
    case "$recorded" in
      *" $pid "*) ;;
      *) out="${out}${pid}	reaped
" ;;
    esac
  done

  printf '%s' "$out"
}

# cleanup_panes <pid-list> — remove the dead tmux pane, if any, belonging to
# each pid in the space-separated <pid-list>. Called ONLY with pids this run
# itself confirmed gone (outcome "reaped" or "already-gone") -- process
# first, pane second (invariant: never the inverse, see header comment).
# Every other outcome ("would-reap", "recycled", "failed") is excluded
# earlier, at the point dead_pids is BUILT (see the case statement in the
# --yes block below) -- a "recycled" or "failed" pid never even reaches
# THIS function's argument list, so it never reaches the proc_alive
# re-probe below either. Corrected 2026-09-21 review round 3, after two
# earlier versions of this comment both claimed the re-probe was what
# spared these pids -- verified false by instrumenting the stubs: zero
# calls to the tmux binary happen for either outcome in the real,
# unwidened script. The two exclusions differ in WHY they are excluded at
# that earlier point, not in HOW (both are excluded identically, before
# this function runs at all):
#   - "recycled" means pid_has_token's identity check failed at signal
#     time -- the pid's ownership was never confirmed, whether it has
#     since died or is now occupied by a live, unrelated process (genuine
#     pid reuse). Because the exclusion happens before this function is
#     ever called, it protects BOTH sub-cases identically and is the ONLY
#     guard for the dead sub-case specifically: IF the case were
#     hypothetically widened to admit "recycled", an alive-at-cleanup pid
#     would still be independently spared by the proc_alive re-probe below
#     (redundant protection, not exercised in the real script), but a
#     dead-at-cleanup pid would NOT be -- the re-probe can't tell a pid
#     that was recycled-then-died from a pid that was ours all along once
#     it's simply dead. Mutation-tested: widening the case to include
#     "recycled" kills that pane under the dedicated
#     recycled-and-dead-at-cleanup fixture below (three tests down), where
#     the unwidened script correctly spares it before ever calling tmux.
#   - "failed" means the process was found alive one second after SIGKILL,
#     AT CLASSIFICATION TIME -- not "is still alive" as an ongoing fact. A
#     zombie collected between that verdict and this function running makes
#     failed-then-dead-at-cleanup reachable, and admitting it would not
#     orphan anything, since the process genuinely is gone by then.
#     Excluding "failed" is consistency with the already-reported exit-70
#     verdict -- a pane whose teammate this run reported as a kill FAILURE
#     should never simultaneously be reported cleaned up -- not orphan
#     prevention. No test here constructs a failed-then-dead-at-cleanup
#     fixture; the existing "failed" pane test keeps the process alive
#     throughout and, like the "recycled"-alive fixture beside it, is
#     excluded at the dead_pids-building stage too, so it pins neither
#     guard specifically for the KILL-vs-SPARE outcome (see that test's own
#     comment) -- admitting the failed-then-dead case would orphan nothing,
#     so there is no unsafe outcome to mutation-test for the way the
#     recycled sub-case needed. That test's fixture DOES still catch a
#     widened case via a stricter, mechanism-level assertion (zero tmux
#     invocations in the passing run): widening to admit "failed" makes
#     cleanup_panes run its loop once instead of returning at the
#     empty-list guard, even though the pane ends up spared either way (the
#     proc_alive re-probe independently protects a genuinely-alive pid) --
#     verified by mutation-testing that specific assertion, not assumed.
#
# On identity: for a "reaped" pid, pid_has_token re-verified the agent-id
# token against a fresh $REAP_PS snapshot immediately before the signal that
# killed it (see reap_batch). For an "already-gone" pid there is NO such
# re-check here or anywhere after candidate selection -- pid_has_token only
# ever runs when proc_alive is true, and "already-gone" means proc_alive was
# already false the first time reap_batch looked, before pid_has_token could
# run at all. So for that outcome specifically, cleanup_panes' only guarantee
# is pane_pid + pane_dead matching a pid this run treated as a candidate; it
# is not an independently re-confirmed identity match. Stated plainly rather
# than implied, since this project has twice shipped a comment asserting a
# mechanism that turned out false.
#
# Never sweeps arbitrary dead panes: a pane is only a candidate when its
# #{pane_pid} is in <pid-list> AND #{pane_dead} is 1. Degrades to a silent
# non-event -- no output, no error -- when tmux is absent, no server is
# running, or none of the reaped pids had a tmux pane at all (an in-process
# backend teammate never spawns a separate `claude` process, so it can never
# appear in $REAP_PS as a candidate in the first place, and therefore never
# reaches this function's pid-list either).
cleanup_panes() {
  local pids="$1" self="${TMUX_PANE:-}" tmux_bin snapshot
  [ -n "${pids# }" ] || return 0
  tmux_bin="${REAP_TMUX%% *}"
  command -v "$tmux_bin" >/dev/null 2>&1 || return 0
  # A failed list-panes (no server running, tmux misconfigured, etc.) is a
  # non-event, not an error -- the `|| return 0` here is load-bearing under
  # set -e: this assignment is a plain top-level statement, not inside a
  # command substitution the way reap_batch's snapshots are, so an
  # unprotected failure here WOULD abort the whole script (see the header
  # comment on reap_batch's own snapshot reads for why that guard is
  # sometimes a no-op and sometimes not -- here it is not a no-op).
  snapshot="$($REAP_TMUX list-panes -a -F '#{pane_id}|#{pane_pid}|#{pane_dead}|#{pane_start_command}' 2>/dev/null)" || return 0
  [ -n "$snapshot" ] || return 0

  local pane_id pane_pid pane_dead start_cmd logged_mkdir=0
  while IFS='|' read -r pane_id pane_pid pane_dead start_cmd; do
    [ -n "$pane_id" ] || continue
    [ "$pane_dead" = "1" ] || continue
    # An empty pane_pid must never reach the pid-list check below: " $pids "
    # vs "*\"  \"*" (an empty pane_pid collapses to two adjacent spaces)
    # would match the leading-space padding of ANY non-empty $pids, killing
    # an unrelated pane that was never a candidate this run. Only reachable
    # if tmux itself ever reports a pane with no pane_pid; guard it anyway
    # since the consequence is a real kill, not a spared no-op.
    [ -n "$pane_pid" ] || continue
    case " $pids " in *" $pane_pid "*) ;; *) continue ;; esac
    [ -n "$self" ] && [ "$pane_id" = "$self" ] && continue
    # Defensive re-probe: never kill a pane whose pane_pid is somehow still
    # alive, even though every pid in <pids> was already confirmed gone by
    # the caller. Belt and suspenders against a stale snapshot.
    proc_alive "$pane_pid" && continue
    if [ "$logged_mkdir" -eq 0 ]; then
      mkdir -p "$(dirname "$TEAM_TEARDOWN_LOG")" 2>/dev/null || true
      logged_mkdir=1
    fi
    # The teardown log is the record that outlives the pane -- the whole
    # coupling with dead-teammate discovery rests on "logged before killed."
    # If the append itself fails (unwritable log dir: disk full mid-
    # SessionEnd, root-owned after a sudo run, etc.), skip the kill rather
    # than silently breaking that guarantee. A leaked pane is the cheaper
    # failure, and the pane is itself the record when the log can't be.
    if printf '[%s] pane cleanup: removing %s (pid %s) start_command=%s\n' \
         "$(date '+%Y-%m-%d %H:%M:%S')" "$pane_id" "$pane_pid" "$start_cmd" \
         >> "$TEAM_TEARDOWN_LOG" 2>/dev/null; then
      $REAP_TMUX kill-pane -t "$pane_id" 2>/dev/null || true
    fi
  done <<< "$snapshot"
}

SELF=$$; PARENT=$PPID
# Self-protection must survive however this script itself got invoked. A
# caller that wraps us in a redirected command substitution (our own test
# harness does: "$(... "$REAP" ... 2>/dev/null)") can interpose an extra
# subshell hop that bash cannot elide, so our real $PPID is our caller's
# caller, not the caller itself. Walk the *whole* ancestor chain (real `ps`,
# never $REAP_PS — that variable is only the mockable candidate table) up to
# PID 1 so every ancestor is protected, not just the immediate parent.
ANCESTORS=" $SELF $PARENT "
walk_pid="$PARENT"
walk_i=0
while [ "$walk_i" -lt 32 ]; do
  case "$walk_pid" in "" | 1) break ;; esac
  next="$(ps -o ppid= -p "$walk_pid" 2>/dev/null)" || next=""
  next="${next// /}"
  [ -n "$next" ] || break
  case "$ANCESTORS" in *" $next "*) break ;; esac
  ANCESTORS="$ANCESTORS$next "
  walk_pid="$next"
  walk_i=$((walk_i + 1))
done

results=""   # pid \t name \t sid8 \t outcome
while IFS="$(printf '\t')" read -r pid name sid8 psid; do
  [ -n "${pid:-}" ] || continue
  case "$ANCESTORS" in *" $pid "*) continue ;; esac
  if [ "$IDLE" -eq 1 ]; then
    case "$IDLE_NAMES" in *" $name "*) ;; *) continue ;; esac
  fi
  if [ "$DEAD_ONLY" -eq 0 ]; then
    case "$sid8" in "$SESSION"*) ;; *)
      case "$psid" in "$SESSION"*) ;; *) continue ;; esac ;; esac
  fi
  outcome="would-reap"
  if [ "$DEAD_ONLY" -eq 1 ]; then
    la_rc=0
    lead_alive "$psid" || la_rc=$?
    case "$la_rc" in
      0) outcome="spared-live-lead" ;;
      2) outcome="spared-unknowable" ;;
    esac
  fi
  results="${results}${pid}	${name}	${sid8}	${outcome}
"
done <<< "$(list_candidates)"

emit_json() {
  printf '{"dry_run":%s,"candidates":[' "$([ "$DO_KILL" -eq 1 ] && echo false || echo true)"
  local first=1
  while IFS="$(printf '\t')" read -r pid name sid8 outcome; do
    [ -n "${pid:-}" ] || continue
    [ $first -eq 1 ] || printf ','
    first=0
    printf '{"pid":%s,"name":"%s","session":"%s","outcome":"%s"}' "$pid" "$name" "$sid8" "$outcome"
  done <<< "$results"
  printf ']}\n'
}

emit_text() {
  if [ "$IDLE" -eq 1 ]; then
    while IFS="$(printf '\t')" read -r n t c s; do
      [ -n "$n" ] && printf 'IDLE %s type=%s cwd=%s\n' "$n" "$t" "$c"
    done <<< "$IDLE_MENU"
  fi
  if [ -z "${results//[[:space:]]/}" ]; then printf 'No teammates matched.\n'; return; fi
  printf '%-8s %-24s %-10s %s\n' PID NAME SESSION OUTCOME
  while IFS="$(printf '\t')" read -r pid name sid8 outcome; do
    [ -n "${pid:-}" ] || continue
    printf '%-8s %-24s %-10s %s\n' "$pid" "$name" "$sid8" "$outcome"
  done <<< "$results"
  [ "$DO_KILL" -eq 1 ] || printf '\nDry run. Re-run with --yes to act.\n'
}

SURVIVORS=0
if [ "$DO_KILL" -eq 1 ]; then
  # Phase 1: collect every would-reap pid before signalling anything, so all
  # of them share one grace window (Task 3 review, Important 1) instead of
  # each paying REAP_GRACE + 1s in sequence. Each target carries its
  # identifying token alongside the pid ("pid|name@session-sid8") so
  # reap_batch can re-verify identity right before it signals.
  targets=""
  while IFS="$(printf '\t')" read -r pid name sid8 outcome; do
    [ -n "${pid:-}" ] || continue
    [ "$outcome" = "would-reap" ] || continue
    targets="$targets ${pid}|${name}@session-${sid8}"
  done <<< "$results"

  batch_out=""
  if [ -n "${targets# }" ]; then
    batch_out="$(reap_batch $targets)"
  fi

  # outcome_for <pid> — look up this pid's line from the batch's output.
  # Defaults to "failed" (the conservative, exit-70-driving direction) if a
  # requested pid is somehow missing from the batch's report.
  outcome_for() {
    local want="$1" bpid boutcome
    while IFS="$(printf '\t')" read -r bpid boutcome; do
      [ -n "${bpid:-}" ] || continue
      if [ "$bpid" = "$want" ]; then printf '%s' "$boutcome"; return 0; fi
    done <<< "$batch_out"
    printf 'failed'
  }

  executed=""
  dead_pids=""
  while IFS="$(printf '\t')" read -r pid name sid8 outcome; do
    [ -n "${pid:-}" ] || continue
    if [ "$outcome" = "would-reap" ]; then
      outcome="$(outcome_for "$pid")"
      [ "$outcome" = "failed" ] && SURVIVORS=$((SURVIVORS + 1))
    fi
    # "recycled" and "failed" are excluded HERE -- this is the actual
    # exclusion point, before cleanup_panes is ever called with either pid
    # -- for different reasons; see cleanup_panes' own header comment
    # (corrected 2026-09-21 review round 3) for the full account: excluding
    # "recycled" is load-bearing (the only guard for a
    # recycled-then-dead-at-cleanup pid, mutation-tested); excluding
    # "failed" is consistency with the exit-70 verdict, not orphan
    # prevention (a failed-then-dead-at-cleanup pid would admit harmlessly
    # if included, it just isn't, by design).
    case "$outcome" in
      reaped|already-gone) dead_pids="$dead_pids $pid" ;;
    esac
    executed="${executed}${pid}	${name}	${sid8}	${outcome}
"
  done <<< "$results"
  results="$executed"

  # Pane cleanup runs LAST, after every process outcome for this batch is
  # final -- process first, pane second, never the inverse (see header
  # comment and the design doc's corrected invariant 1). Only pids this run
  # itself confirmed gone are ever passed in; "recycled" and "failed" pids
  # are excluded above and never reach cleanup_panes.
  cleanup_panes "$dead_pids"
fi

# The reconcile marker is written whatever the selection was (even an empty
# one) -- Task 3's spawn gate treats "a reconcile just ran" and "it found
# someone to reuse" as separate questions; a run that reaped nothing still
# proves the check happened and re-opens the window. Markers older than 24h
# are pruned on write so the directory doesn't grow unbounded across many
# sessions over time.
if [ "$IDLE" -eq 1 ] && [ "$DO_KILL" -eq 1 ]; then
  if mkdir -p "$TEAM_RECONCILE_DIR" 2>/dev/null; then
    find "$TEAM_RECONCILE_DIR" -type f -mmin +1440 -delete 2>/dev/null || true
    : > "$TEAM_RECONCILE_DIR/$CLAUDE_CODE_SESSION_ID" 2>/dev/null || true
  fi
fi

if [ "$AS_JSON" -eq 1 ]; then emit_json; else emit_text; fi
[ "$SURVIVORS" -eq 0 ] || exit 70
exit 0
