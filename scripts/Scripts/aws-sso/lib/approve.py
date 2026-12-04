# approve.py — run by lib/approve inside browser-harness (helpers pre-imported).
# Opens AWS_SSO_URL and clicks AWS's own confirm/allow buttons until the request is approved.
# Clicks only on AWS sign-in hosts and only buttons named in BUTTONS. On the identity
# provider it never clicks or types: a sign-in form there means the user is needed.
# Prints one line: "RESULT: approved | idp-login | timeout:<host>".
import os, time, json
from urllib.parse import urlparse

URL = os.environ["AWS_SSO_URL"]
deadline = time.time() + float(os.environ.get("AWS_SSO_APPROVE_TIMEOUT", "120"))
# AWS_SSO_APPROVE_HOSTS overrides the list for tests only
AWS = tuple(os.environ.get("AWS_SSO_APPROVE_HOSTS", "signin.aws,awsapps.com,amazonaws.com").split(","))
BUTTONS = ("confirm and continue", "allow access", "allow")
DONE = ("request approved", "you can close this window", "you may now close this window")
# an IdP page that asks the user for something (Google: email, password, account chooser)
IDP_ASKS = """return !!document.querySelector('input[type=email], input[type=password], #identifierId')
  || /choose an account|verify it.s you|sign in/i.test(document.title + ' ' + (document.body ? document.body.innerText.slice(0, 400) : ''))"""
FIND = """return JSON.stringify([...document.querySelectorAll('button, input[type=submit], a[role=button]')]
  .filter(b => b.offsetParent !== null && !b.disabled)
  .map((b, i) => [i, (b.innerText || b.value || '').trim().toLowerCase()]))"""
CLICK = """const b = [...document.querySelectorAll('button, input[type=submit], a[role=button]')]
  .filter(b => b.offsetParent !== null && !b.disabled)[%d]; if (b) { b.click(); return true } return false"""


def on(host, domains):
    return any(host == d or host.endswith("." + d) for d in domains)


new_tab(URL)
result, host, idp_since, last_click = None, "", None, 0.0
while time.time() < deadline:
    time.sleep(1.0)
    try:
        host = urlparse(js("location.href") or "").hostname or ""
        text = (js("return document.body ? document.body.innerText : ''") or "").lower()
    except Exception:
        continue
    if on(host, AWS):
        idp_since = None
        if any(d in text for d in DONE):
            result = "approved"
            break
        if time.time() - last_click < 3:   # let the click navigate before looking again
            continue
        for i, label in json.loads(js(FIND) or "[]"):
            if label in BUTTONS:
                js(CLICK % i)
                last_click = time.time()
                break
    elif host:
        # a signed-in IdP only redirects through; one that waits and asks needs the user
        try:
            asks = js(IDP_ASKS)
        except Exception:
            asks = False
        if asks:
            idp_since = idp_since or time.time()
            if time.time() - idp_since > 4:
                result = "idp-login"
                break
print("RESULT: " + (result or "timeout:" + (host or "none")))
