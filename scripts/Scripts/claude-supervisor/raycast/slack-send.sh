#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Send Slack link to Claude session
# @raycast.mode silent

# Optional parameters:
# @raycast.icon 💬
# @raycast.packageName Claude supervisor
# @raycast.description Copy a Slack message link first (select the message, press L). Opens the session picker in tmux.

# Brings the terminal forward and opens slack-send in a tmux popup on the most
# recently active client. Add this folder in Raycast (Settings → Extensions → Script
# Commands → Add Directories) and give the command a hotkey.
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
client=$(tmux list-clients -F '#{client_activity} #{client_name}' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2)
[ -n "$client" ] || { echo "no tmux client attached"; exit 1; }
open -a "${SLACK_SEND_TERMINAL:-WezTerm}"
tmux display-popup -c "$client" -E -w 80% -h 60% -T ' Slack → Claude ' \
  "SLACK_SEND_CLIENT='$client' $HOME/Scripts/claude-supervisor/bin/slack-send"
