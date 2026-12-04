#!/usr/bin/env bash
# Tests for bin/aws-sso-login with a fake `aws` and a fake approver: never touches
# ~/.aws, the real AWS CLI, Chrome or the real state dir.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; }

# fake aws: profiles p0 (no session) and p1 (session "work"); "live" file = logged in
cat >"$T/aws" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/calls"
case "$1 $2" in
  "sts get-caller-identity") [ -e "$FAKE/live" ] ;;
  "configure list-profiles") printf 'p0\np1\n' ;;
  "configure get") [ "$5" = p1 ] && echo work; true ;;
  "sso login")
    [ -e "$FAKE/no-url" ] && { echo "boom: cannot start" >&2; exit 1; }
    cmd=${BROWSER//%s/https://eu-west-2.signin.aws/platform/authorize?request_uri=x}
    $cmd
    for _ in $(seq 40); do [ -e "$FAKE/approved" ] && { touch "$FAKE/live"; exit 0; }; sleep 0.25; done
    sleep 30 ;;   # never approved: wait until killed
esac
EOF
# fake approver: behaviour from $FAKE/scenario; records the URL it got
cat >"$T/approve" <<'EOF'
#!/usr/bin/env bash
echo "$1" >>"$FAKE/approve-urls"
sleep "$(cat "$FAKE/approve-delay" 2>/dev/null || echo 0)"
case $(cat "$FAKE/scenario") in
  approved) touch "$FAKE/approved"; echo "RESULT: approved" ;;
  idp) echo "RESULT: idp-login" ;;
  noresult) echo "something broke" >&2 ;;
  approved-no-cli) echo "RESULT: approved" ;;
esac
EOF
chmod +x "$T/aws" "$T/approve"

run() {   # run [args...] -> sets rc, out; fresh fake state each time unless KEEP=1
  [ "${KEEP:-0}" = 1 ] || { rm -rf "$T/f"; mkdir -p "$T/f"; }
  out=$(FAKE=$T/f AWS_SSO_AWS=$T/aws AWS_SSO_APPROVE=$T/approve AWS_SSO_STATE=$T/f/state \
        "$HERE/bin/aws-sso-login" "$@" --timeout 5 2>&1); rc=$?
}
prep() { rm -rf "$T/f"; mkdir -p "$T/f"; for a in "$@"; do eval "$a"; done; }

# 1. already logged in: nothing to do, no login started
prep 'touch $T/f/live'; KEEP=1 run --profile p1
[ $rc = 0 ] && ! grep -q "sso login" "$T/f/calls" && ok "already logged in: exit 0, no login" || bad "already logged in" "rc=$rc"

# 2. logged out, approver approves: logged in, URL passed through, logged
prep 'echo approved >$T/f/scenario'; KEEP=1 run --profile p1
[ $rc = 0 ] && [ -e "$T/f/live" ] && grep -q '^https://eu-west-2.signin.aws/platform/authorize?request_uri=x$' "$T/f/approve-urls" \
  && grep -q 'approved session=work profile=p1' "$T/f/state/log" \
  && ok "approver approves: exit 0, logged in, URL handed over, logged" || bad "approver approves" "rc=$rc out=$out"
grep -q -- "--sso-session work --use-device-code" "$T/f/calls" && ok "login uses the profile's sso-session and device code" || bad "login args"

# 3. IdP wants a sign-in: exit 2, tells you, the pending CLI login is stopped
prep 'echo idp >$T/f/scenario'; KEEP=1 run --profile p1
sleep 0.5
[ $rc = 2 ] && echo "$out" | grep -q "identity provider wants you to sign in" && grep -q 'needs-you: idp-login' "$T/f/state/log" \
  && ok "IdP sign-in needed: exit 2 with the message" || bad "IdP sign-in" "rc=$rc out=$out"
pgrep -f "$T/aws sso login" >/dev/null && bad "pending CLI login left running" || ok "pending CLI login stopped"

# 4. approver gives no result: exit 2, shows its error
prep 'echo noresult >$T/f/scenario'; KEEP=1 run --profile p1
[ $rc = 2 ] && echo "$out" | grep -q "approver failed" && echo "$out" | grep -q "something broke" \
  && ok "approver failure: exit 2 with its stderr" || bad "approver failure" "rc=$rc out=$out"

# 5. approver says approved but the CLI never finishes: not trusted
prep 'echo approved-no-cli >$T/f/scenario'; KEEP=1 run --profile p1
[ $rc = 2 ] && echo "$out" | grep -q "did not finish" && ok "approved without CLI login: exit 2" || bad "approved without CLI" "rc=$rc out=$out"

# 6. the CLI fails before giving a URL: exit 1 with its output
prep 'touch $T/f/no-url'; KEEP=1 run --profile p1
[ $rc = 1 ] && echo "$out" | grep -q "boom: cannot start" && ok "no approval URL: exit 1 with CLI output" || bad "no URL" "rc=$rc out=$out"

# 7. --sso-session alone finds a profile to check with
prep 'touch $T/f/live'; KEEP=1 run --sso-session work
[ $rc = 0 ] && grep -q "sts get-caller-identity --profile p1" "$T/f/calls" && ok "--sso-session picks a matching profile" || bad "--sso-session" "rc=$rc"

# 8. a profile without an sso_session: exit 1
run --profile p0
[ $rc = 1 ] && echo "$out" | grep -q "need --profile or --sso-session" && ok "profile without sso_session: exit 1" || bad "no session" "rc=$rc out=$out"

# 9. status
prep 'touch $T/f/live'; KEEP=1 run status --profile p1; [ $rc = 0 ] && ok "status logged in: 0" || bad "status in"
prep; KEEP=1 run status --profile p1; [ $rc = 2 ] && ok "status logged out: 2" || bad "status out" "rc=$rc"

# 10. two at once: one login, both succeed
prep 'echo approved >$T/f/scenario' 'echo 1 >$T/f/approve-delay'
( KEEP=1 run --profile p1; echo $rc >"$T/r1" ) & ( sleep 0.2; KEEP=1 run --profile p1; echo $rc >"$T/r2" ) & wait
n=$(grep -c "sso login" "$T/f/calls")
[ "$(cat "$T/r1")" = 0 ] && [ "$(cat "$T/r2")" = 0 ] && [ "$n" = 1 ] && ok "concurrent runs: one login, both exit 0" \
  || bad "concurrent" "r1=$(cat "$T/r1") r2=$(cat "$T/r2") logins=$n"

# 11. a stale lock from a dead process is taken over
prep 'echo approved >$T/f/scenario' 'mkdir -p $T/f/state/lock' 'echo 999999 >$T/f/state/lock/pid'
KEEP=1 run --profile p1
[ $rc = 0 ] && ok "stale lock taken over" || bad "stale lock" "rc=$rc out=$out"
[ ! -e "$T/f/state/lock" ] && ok "lock released after the run" || bad "lock left behind"

# 12. capture-url always exits 0, even when it cannot write
"$HERE/lib/capture-url" /nonexistent/dir/file https://x 2>/dev/null; [ $? = 0 ] && ok "capture-url exits 0 on write failure" || bad "capture-url exit"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
