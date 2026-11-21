#!/usr/bin/env bash
# UserPromptSubmit hook: add the standing policy in policy.md to every prompt of every
# session, so editing it changes running sessions without restarting them.
# HTML comments in policy.md are ignored; an empty policy adds nothing.
# The policy is per machine: ${XDG_CONFIG_HOME:-~/.config}/claude-supervisor/policy.md
# (bin/install creates it from policy.example.md).
f=${CLAUDE_POLICY_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-supervisor/policy.md}
cat >/dev/null
[ -r "$f" ] || exit 0
body=$(perl -0pe 's/<!--.*?-->//gs' "$f" | sed -e '/^[[:space:]]*$/d')
[ -n "$body" ] || exit 0
printf 'Standing policy set by the user for all their Claude sessions (it overrides your defaults until they remove it; follow it, and mention it if it stops you doing something asked):\n%s\n' "$body"
