---
name: slack-mark-read
description: Use when the user asks to mark Slack channels or their threads as read ("mark everything in #x as read", "clear the unread threads in these channels"). Marks every unread thread reply and the channel itself as read, once, for the channels named.
---

# slack-mark-read

Run once, when the user asks, for the channels they name. Never schedule it,
loop it, or run it again unasked.

```bash
~/.claude/skills/slack-mark-read/scripts/slack-mark-read [--dry-run] CHANNEL [CHANNEL...]
```

- CHANNEL: a name (`eng-x` or `#eng-x`) or an ID (`C0...`).
- `--dry-run` only counts the unread threads per channel.
- Prints the unread count, then `threads marked: N; still unread: M`. Exit 0 when
  nothing is left unread, 1 if some still are, 2 on a setup error (bad channel
  name, missing login).
- About 30–60s whatever the count; most of it is reading Slack's Threads view.

## Why not the Slack MCP tool

- `conversations_mark` in the Slack MCP server is off unless `SLACK_MCP_MARK_TOOL`
  is set, and it only marks a channel's main history, never thread replies.
- Unread thread replies need Slack's web-client methods
  `subscriptions.thread.getView` and `subscriptions.thread.mark`, which work only
  with a browser-session login (`xoxc` token plus `d` cookie).

## Login

Reads `SLACK_MCP_XOXC_TOKEN` and `SLACK_MCP_XOXD_TOKEN` from the environment, the
same login the Slack MCP server uses. Never prints them. If they are missing or
the call says `invalid_auth`, tell the user the browser login needs refreshing;
don't hunt for tokens elsewhere.

## Lessons

- Mark each thread up to its **newest** reply: the larger of the root's
  `latest_reply` and the `ts` of its `unread_replies`. `latest_replies` in the
  view can be stale (it equals the last-read point), and marking up to it
  changes nothing while still returning `ok`.
- The Threads view pages by `current_ts`; one pass can miss threads, so the
  script repeats (up to 6 rounds) until a pass finds none. That is one run, not
  a loop over time.
