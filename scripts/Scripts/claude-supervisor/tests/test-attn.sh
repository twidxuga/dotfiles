#!/usr/bin/env bash
# Tests for bin/attn and bin/policy-hook.sh on a private tmux server (tmux -L) with a
# fake CLAUDE_HOME: never touches the real tmux server or ~/.claude.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
ATTN=$here/bin/attn POLICY=$here/bin/policy-hook.sh
sock=attntest-$$ tmp=$(mktemp -d)
export CLAUDE_HOME=$tmp/claude ATTN_TMUX="tmux -L $sock" ATTN_SUPERVISOR_DIR=$tmp/sup
export ATTN_DIR=$tmp/sup/state/attention
T() { tmux -L "$sock" "$@"; }
trap 'T kill-server 2>/dev/null; [ ${#PIDS[@]} -gt 0 ] && kill "${PIDS[@]}" 2>/dev/null; rm -rf "$tmp"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

mkdir -p "$CLAUDE_HOME/sessions" "$ATTN_SUPERVISOR_DIR"
T -f /dev/null new-session -d -s w -n one -x 200 -y 50
T new-window -t w -n two; T new-window -t w -n three
p1=$(T display -p -t w:one '#{pane_id}') p2=$(T display -p -t w:two '#{pane_id}')
p3=$(T display -p -t w:three '#{pane_id}')
w1=$(T display -p -t w:one '#{window_id}') w2=$(T display -p -t w:two '#{window_id}')
reg() { # sid pane kind agentName entrypoint — registered under this shell's pid-like
  # name so `status` (which needs a live pid) sees it: use our own pid plus a counter
  REGN=$((${REGN:-0} + 1)); local pid=$$
  [ "$REGN" -gt 1 ] && { sleep 600 & pid=$!; disown "$pid"; PIDS+=("$pid"); }
  printf '{"pid":%s,"sessionId":"%s","kind":"%s","tmux":"w:@x.%s","name":"%s","status":"idle","entrypoint":"%s"%s}\n' \
    "$pid" "$1" "$3" "$2" "name-$1" "${5:-cli}" "${4:+,\"agentName\":\"$4\"}" >"$CLAUDE_HOME/sessions/$pid.json"
}
PIDS=()
reg s1 "$p1" interactive; reg s2 "$p2" interactive; reg s3 "$p3" interactive
reg tm "$p3" interactive teammate1; reg bg "$p3" bg
hook() { jq -nc --arg e "$1" --arg s "$2" --arg t "${3:-}" --arg m "${4:-}" --arg c "${5:-/work}" \
  '{hook_event_name:$e, session_id:$s, notification_type:$t, message:$m, cwd:$c}' | "$ATTN" hook; }
attn_of() { T show -wqv -t "$1" @attn; }

hook Notification s1 permission_prompt "Claude needs your permission to use Bash"
ok "permission marks window" '[ "$(attn_of "$w1")" = permission ]'
ok "state file written" '[ "$(jq -r .reason "$ATTN_DIR/s1.json")" = permission ]'
hook Stop s1
ok "Stop replaces the mark with finished" '[ "$(attn_of "$w1")" = finished ]'
hook Notification s2 elicitation_dialog "Claude has a question"
ok "elicitation is a question" '[ "$(attn_of "$w2")" = question ]'
hook UserPromptSubmit s2
hook Notification s2 agent_completed "teammate done"
ok "agent_completed does not mark" '[ ! -e "$ATTN_DIR/s2.json" ]'
hook Notification s2 quota_auto_resume_fired "resumed"
ok "quota notices do not mark" '[ ! -e "$ATTN_DIR/s2.json" ]'
hook Notification s2 agent_needs_input "rev-a needs input"
ok "agent_needs_input is a question" '[ "$(attn_of "$w2")" = question ] && grep -q "teammate or subagent" "$ATTN_DIR/s2.json"'
hook UserPromptSubmit s2
ok "UserPromptSubmit clears window" '[ -z "$(attn_of "$w2")" ] && [ ! -e "$ATTN_DIR/s2.json" ]'
hook Notification tm permission_prompt x
ok "teammate never marked" '[ ! -e "$ATTN_DIR/tm.json" ]'
hook Stop bg
ok "background session never marked" '[ ! -e "$ATTN_DIR/bg.json" ]'
hook Stop s3 "" "" "$ATTN_SUPERVISOR_DIR"
ok "supervisor never marked" '[ ! -e "$ATTN_DIR/s3.json" ]'
hook Stop unknown
ok "unregistered session ignored" '[ ! -e "$ATTN_DIR/unknown.json" ]'
hook PreToolUse s1
ok "other events ignored" '[ "$(attn_of "$w1")" = finished ]'

# two marked sessions in one window: the higher reason shows; clearing one leaves the other
reg s4 "$p1" interactive
hook Notification s4 permission_prompt "needs permission"
ok "higher reason wins in shared window" '[ "$(attn_of "$w1")" = permission ]'
hook SessionEnd s4
ok "SessionEnd drops back to the other session" '[ "$(attn_of "$w1")" = finished ]'

hook Notification s2 idle_prompt "Claude is waiting for your input"
out=$("$ATTN" list)
ok "list shows both, with window names" 'grep -q "w:0 one" <<<"$out" && grep -q "w:1 two" <<<"$out"'
ok "list --json is an array of 2" '[ "$("$ATTN" list --json | jq length)" = 2 ]'
sl=$(echo '{}' | "$ATTN" statusline)
ok "statusline counts and names" 'grep -q "2 need you" <<<"$sl" && grep -q "1:two (waiting)" <<<"$sl"'

"$ATTN" clear-window "$w1"
ok "clear-window clears marker and state" '[ -z "$(attn_of "$w1")" ] && [ ! -e "$ATTN_DIR/s1.json" ]'
T kill-window -t w:two
"$ATTN" list >/dev/null
ok "list prunes sessions whose pane is gone" '[ ! -e "$ATTN_DIR/s2.json" ]'
ok "statusline when nothing pending" 'echo "{}" | "$ATTN" statusline | grep -q "nothing needs you"'

# a window you are viewing is not flagged (needs an attached client)
# attach a client through a pty: BSD script takes the command as arguments, GNU as -c
if script --version 2>/dev/null | grep -q util-linux; then
  ( sleep 4 ) | script -qc "tmux -L $sock attach -t w:three" /dev/null >/dev/null 2>&1 &
else
  ( sleep 4 ) | script -q /dev/null tmux -L "$sock" attach -t w:three >/dev/null 2>&1 &
fi
client=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(T list-clients)" ] && break; sleep 0.2; done
hook Stop s3
ok "pane on screen is not flagged" '[ ! -e "$ATTN_DIR/s3.json" ]'
T detach-client -a 2>/dev/null; T detach-client 2>/dev/null; wait "$client"

# a session busy again (per the registry) loses its mark
reg busy1 "$p3" interactive
hook Stop busy1 2>/dev/null; T set -w -t "$(T display -p -t "$p3" '#{window_id}')" @attn finished
jq -n --arg p "$p3" '{reason:"waiting", session_id:"busy1", pane:$p, window:"x", since:0}' >"$ATTN_DIR/busy1.json"
f=$(grep -l '"busy1"' "$CLAUDE_HOME"/sessions/*.json); jq '.status = "busy"' "$f" >"$f.t" && mv "$f.t" "$f"
"$ATTN" list >/dev/null
ok "busy session's mark is pruned" '[ ! -e "$ATTN_DIR/busy1.json" ]'

# team and subagent awareness
T new-window -t w -n four; p4=$(T display -p -t w:four '#{pane_id}'); w4=$(T display -p -t w:four '#{window_id}')
reg lead1234-aaaa "$p4" interactive
mkdir -p "$CLAUDE_HOME/teams/session-lead1234"
T split-window -t w:four; pt=$(T display -p -t w:four '#{pane_id}')
team() { jq -n --arg p "$pt" --argjson a "$1" '{leadSessionId:"lead1234-aaaa", members:[
  {name:"team-lead", tmuxPaneId:"leader", isActive:null},
  {name:"rev", tmuxPaneId:$p, isActive:$a}, {name:"gone", tmuxPaneId:"%999", isActive:true}]}' \
  >"$CLAUDE_HOME/teams/session-lead1234/config.json"; }
team true
hook Stop lead1234-aaaa
ok "Stop while a teammate works: not marked" '[ ! -e "$ATTN_DIR/lead1234-aaaa.json" ] && [ -z "$(attn_of "$w4")" ]'
st=$("$ATTN" status --json | jq -c '.[] | select(.session_id == "lead1234-aaaa")')
ok "status: dead-pane member not counted" '[ "$(jq .team_size <<<"$st")" = 1 ] && [ "$(jq .team_working <<<"$st")" = 1 ]'
ok "status: idle lead with working team does not need you" '[ "$(jq -r .needs_you <<<"$st")" = "" ]'
ok "status text says on team" '"$ATTN" status | grep "name-lead1234-aaaa" | grep -q "on team"'
team false
mkdir -p "$CLAUDE_HOME/projects/-x/lead1234-aaaa/subagents"; touch "$CLAUDE_HOME/projects/-x/lead1234-aaaa/subagents/a.jsonl"
hook Stop lead1234-aaaa
ok "Stop while a subagent works: not marked" '[ ! -e "$ATTN_DIR/lead1234-aaaa.json" ]'
touch -t 2001010000 "$CLAUDE_HOME/projects/-x/lead1234-aaaa/subagents/a.jsonl"
hook Stop lead1234-aaaa
ok "Stop once team and subagents are done: finished" '[ "$(attn_of "$w4")" = finished ]'
st=$("$ATTN" status --json | jq -c '.[] | select(.session_id == "lead1234-aaaa")')
ok "status: idle lead with nobody working needs you" '[ "$(jq -r .needs_you <<<"$st")" = finished ]'
"$ATTN" clear-window "$w4"
st=$("$ATTN" status --json | jq -c '.[] | select(.session_id == "lead1234-aaaa")')
ok "status: idle lead already visited does not need you" '[ "$(jq -r .needs_you <<<"$st")" = "" ]'
reg sdk1 "$p4" interactive "" sdk-cli
hook Notification sdk1 permission_prompt x
ok "sdk-cli (plugin worker) sessions never marked" '[ ! -e "$ATTN_DIR/sdk1.json" ]'
ok "status omits sdk-cli sessions" '! "$ATTN" status | grep -q name-sdk1'

f=$(grep -l '"lead1234-aaaa"' "$CLAUDE_HOME"/sessions/*.json); jq --arg d "$ATTN_SUPERVISOR_DIR" '.cwd = $d' "$f" >"$f.t" && mv "$f.t" "$f"
ok "status omits the supervisor itself" '! "$ATTN" status | grep -q name-lead1234-aaaa'

# policy hook
pf=$tmp/policy.md
printf '<!--\n- example rule\n-->\n\n' >"$pf"
ok "comment-only policy adds nothing" '[ -z "$(echo {} | CLAUDE_POLICY_FILE=$pf "$POLICY")" ]'
printf '<!-- header -->\n- Only one Docker test run at a time.\n' >"$pf"
pol=$(echo {} | CLAUDE_POLICY_FILE=$pf "$POLICY")
ok "policy rule injected" 'grep -q "Only one Docker test run" <<<"$pol" && ! grep -q header <<<"$pol"'
ok "missing policy file is fine" '[ -z "$(echo {} | CLAUDE_POLICY_FILE=$tmp/nope "$POLICY")" ]'

# installer: registers hooks idempotently, replaces the old ~/.claude/supervisor ones,
# keeps unrelated hooks, creates the policy file once
fake=$tmp/home; mkdir -p "$fake/.claude"
jq -n '{hooks:{Stop:[{hooks:[{type:"command",command:"other-hook"}]},
  {hooks:[{type:"command",command:"$HOME/.claude/supervisor/bin/attn hook"}]}]}}' >"$fake/.claude/settings.json"
inst() { CLAUDE_HOME=$fake/.claude XDG_CONFIG_HOME=$fake/.config "$here/bin/install" >/dev/null; }
inst; inst
sj=$fake/.claude/settings.json
ok "install: one attn hook per event after two runs" '[ "$(jq "[.hooks.Stop[].hooks[].command | select(test(\"claude-supervisor\"))] | length" "$sj")" = 1 ] && [ "$(jq "[.hooks.UserPromptSubmit[].hooks[].command] | length" "$sj")" = 2 ]'
ok "install: old ~/.claude/supervisor hook removed" '! grep -q "/.claude/supervisor/" "$sj"'
ok "install: unrelated hooks kept" 'grep -q other-hook "$sj"'
ok "install: settings backed up" 'ls "$fake/.claude"/settings.json.bak-* >/dev/null 2>&1'
ok "install: policy file created" '[ -s "$fake/.config/claude-supervisor/policy.md" ]'
echo "keep me" >>"$fake/.config/claude-supervisor/policy.md"; inst
ok "install: existing policy kept" 'grep -q "keep me" "$fake/.config/claude-supervisor/policy.md"'

# notes: last prompt and last reply per session, shown by `status`
nd=$(dirname "$ATTN_DIR")/notes
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"n1","cwd":"/work","prompt":"\n**Check** `#12` please\nmore"}' | "$here/bin/attn" hook
ok "note: prompt's first line, markdown stripped" '[ "$(jq -r .asked "$nd/n1.json")" = "Check #12 please" ]'
printf '%s' '{"hook_event_name":"Stop","session_id":"n1","cwd":"/work","last_assistant_message":"## Done: merged\nrest"}' | "$here/bin/attn" hook
ok "note: reply's first line kept with the prompt" '[ "$(jq -r .said "$nd/n1.json")" = "Done: merged" ] && [ "$(jq -r .asked "$nd/n1.json")" = "Check #12 please" ]'
tp=$fake/t.jsonl
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"Older reply"}]}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"Final answer here\nmore"}]}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"·"}]}}' '{"type":"user"}' >"$tp"
printf '%s' "{\"hook_event_name\":\"Stop\",\"session_id\":\"n2\",\"cwd\":\"/work\",\"transcript_path\":\"$tp\"}" | "$here/bin/attn" hook
ok "note: transcript fallback takes the last real reply" '[ "$(jq -r .said "$nd/n2.json")" = "Final answer here" ]'
printf '%s' "{\"hook_event_name\":\"Stop\",\"session_id\":\"n3\",\"cwd\":\"$ATTN_SUPERVISOR_DIR\",\"last_assistant_message\":\"x\"}" | "$here/bin/attn" hook
ok "note: supervisor not noted" '[ ! -e "$nd/n3.json" ]'
printf '%s' '{"hook_event_name":"SessionEnd","session_id":"n1","cwd":"/work"}' | "$here/bin/attn" hook
ok "note: SessionEnd removes it" '[ ! -e "$nd/n1.json" ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
