#!/usr/bin/env bash
# Tests for lib/approve + lib/approve.py in a real, throwaway headless Chrome (own profile
# and port) against local pages: 127.0.0.1 plays AWS, localhost plays the identity
# provider. Needs Google Chrome and browser-harness; touches no real profile or site.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); W=$T/www; mkdir -p "$W"
PORT=$((18000 + RANDOM % 1000))
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; }

A=http://127.0.0.1:$PORT I=http://localhost:$PORT
page() { printf '<!doctype html><title>%s</title><body>%s</body>\n' "$2" "$3" >"$W/$1.html"; }
btn() { printf '<button onclick="fetch(\x27/hit-%s\x27).finally(()=>location=\x27%s\x27)">%s</button>' "$1" "$2" "$3"; }
# AWS flow: confirm -> allow -> approved
page start "Authorize" "<p>Code ABCD-EFGH</p>$(btn confirm "$A/allow.html" "Confirm and continue") $(btn cancel "$A/cancel.html" "Cancel")"
page allow "Allow access" "<p>Allow botocore-client to access your data?</p>$(btn deny "$A/cancel.html" "Deny access") $(btn allow "$A/done.html" "Allow access")"
page done "Approved" "<h1>Request approved</h1><p>You can close this window.</p>"
# signed-in IdP: passes straight through back to AWS
page via-idp "Redirect" "<script>setTimeout(()=>location='$I/sso.html', 300)</script>"
page sso "Signing in" "<script>setTimeout(()=>location='$A/allow.html', 1000)</script>"
# IdP that wants a sign-in (has an Allow-looking button it must not press)
page to-login "Redirect" "<script>location='$I/login.html'</script>"
page login "Sign in - Google Accounts" "<input type=email id=identifierId> $(btn idp-next "$I/login.html" "Next") $(btn idp-allow "$I/login.html" "Allow")"
# a non-AWS page with only an Allow button and no sign-in form: never clicked, times out
page to-decoy "Redirect" "<script>location='$I/decoy.html'</script>"
page decoy "Permissions" "$(btn decoy "$I/decoy.html" "Allow")"

(cd "$W" && exec python3 -m http.server "$PORT" --bind 127.0.0.1) >"$T/http.log" 2>&1 &
srv=$!
trap 'kill $srv 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 20); do curl -s "$A/start.html" >/dev/null && break; sleep 0.2; done

approve() {   # approve URL TIMEOUT -> sets res; a fresh Chrome profile and port each run
  res=$(AWS_SSO_TEST=1 AWS_SSO_APPROVE_HOSTS=127.0.0.1 AWS_SSO_CHROME_DIR=$T/chrome-$RANDOM \
        AWS_SSO_CHROME_PORT=$((19000 + RANDOM % 1000)) "$HERE/lib/approve" "$1" "$2" 2>&1 | sed -n 's/^RESULT: //p')
}
hits() { grep -o "GET /hit-$1" "$T/http.log" | wc -l | tr -d ' '; }

approve "$A/start.html" 30
[ "$res" = approved ] && ok "AWS confirm + allow pages: approved" || bad "confirm+allow" "res=$res"
[ "$(hits confirm)" = 1 ] && [ "$(hits allow)" = 1 ] && [ "$(hits cancel)" = 0 ] && [ "$(hits deny)" = 0 ] \
  && ok "clicked Confirm and Allow once each, never Cancel or Deny" || bad "buttons pressed" "$(grep -o 'GET /hit-[a-z-]*' "$T/http.log" | tr '\n' ' ')"

approve "$A/via-idp.html" 30
[ "$res" = approved ] && ok "signed-in IdP redirect passes through: approved" || bad "IdP pass-through" "res=$res"

: >"$T/http.log"
approve "$A/to-login.html" 30
[ "$res" = idp-login ] && ok "IdP sign-in form: idp-login" || bad "IdP sign-in" "res=$res"
[ "$(hits idp-next)" = 0 ] && [ "$(hits idp-allow)" = 0 ] && ok "nothing clicked on the IdP page" || bad "clicked on the IdP"

approve "$A/to-decoy.html" 8
case $res in timeout:localhost) ok "non-AWS Allow page: times out" ;; *) bad "decoy" "res=$res" ;; esac
[ "$(hits decoy)" = 0 ] && ok "non-AWS Allow button never clicked" || bad "decoy clicked"

approve "http://example.com/x" 5
case $res in error:not\ an\ https\ url) ok "plain http URL refused" ;; *) bad "http refused" "res=$res" ;; esac

sleep 1
pgrep -f "remote-debugging-port=19[0-9][0-9][0-9]" >/dev/null && bad "test Chrome left running" || ok "no Chrome left running"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
