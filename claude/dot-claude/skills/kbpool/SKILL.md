---
name: kbpool
description: Use to find out what the other live Claude sessions on this machine are for and working on, and which of them owns or knows about a topic, before digging into an unfamiliar area, when a "kbpool:" hook note names a peer session, when another session's message asks you something, or when the user asks what the other sessions are doing. Shows each session's role and current work, ranks sessions by ownership and related recent work, and sets out how to ask and answer between sessions with SendMessage.
---

# kbpool

Many Claude sessions run on this laptop at once, often in the same repo, and each
holds knowledge the others re-derive: a root cause already found, a credential
already made, a file another session is changing. kbpool lets a session know which
others are live, what each is doing, and who has worked on something, so it can
read that work or ask instead of starting from zero.

## How it works

Sessions don't write summaries for each other. Self-maintained summaries cost every
session tokens, go stale, and get forgotten. Instead:

- **A directory you pull, derived on read.** Each session's card is built when you
  ask, from data that already exists:
  - the session registry: name, cwd, busy or idle;
  - its transcript: title, role (the first thing it was asked), recent prompts
    and replies;
  - a one-line focus, if the session set one.
- **Who owns what, who knows what.** Sessions are named for what they own
  ("watcher", "PRD 11", "test runtime"). `kbpool who` ranks live sessions by
  ownership (the topic is in their name, title, focus or role, or you named the
  session) and by related prompts and replies in the last 48h, and shows the
  lines that matched.
- **A push when it matters.** Hooks speak up:
  - at session start: the list of live sessions and what each is for;
  - on a prompt that names a session, matches what one owns, or shares rare
    terms with its recent work (once per topic, at most every 45 min per peer);
  - when you edit a file another live session edited in the last few hours.
- **Asking uses the built-in channel.** That's `SendMessage` to the session's
  name, which already handles delivery, throttling and loop limits.

## Commands

```bash
kbpool peers                 # one card per live session: status, title, role, last ask, last reply, edited files
kbpool show NAME             # fuller card: last 5 asks and 3 replies
kbpool who TOPIC...          # sessions ranked by ownership and related work in the last 48h, with the matching lines
kbpool who --all TOPIC...    # the same over everything kbpool has digested from each transcript
kbpool focus "one line"      # say what you are on (shown on your card and matched as ownership); --clear removes it
kbpool index                 # rebuild the word-weight index now (refreshed every 6h on use)
```

NAME matches the session name exactly, by prefix, by substring, or as a session id
prefix.

## Asking another session

**Only live sessions can be asked or given work.** SendMessage reaches running
sessions only. A memory note or an old message that names a session as the owner
of something ("billing-fixes owns code changes") goes stale when that session
ends. Before routing work to a named session, run `kbpool show NAME`: if it says
"Not running", tell the user (it shows how to resume it), find a live owner with
`kbpool who`, or do the work yourself. Never tell the user to send work to a
session you haven't checked is running.


1. Run `kbpool who <topic>`, or use the session a hook note named.
2. **Ask the owner first.** If a session owns the area (its name or role says so),
   ask it before working things out yourself: it holds context you'd re-derive.
   If it only touched the topic in passing, the matched lines may already answer
   you; `kbpool show NAME` shows more.
3. Send `SendMessage` to the session's name with one self-contained question:
   - what you are doing;
   - what you already know;
   - exactly what you need.
   End it with "answer from what you already know; don't start new work for this".
4. Don't wait idle for the reply. An idle session answers soon. A busy one sees the
   message between tool calls. Carry on and use the answer when it arrives.
5. Keep cost down:
   - Every message is a turn in the other session, on the user's quota.
   - Send one question per topic, with no follow-up chains unless the answer
     raised a real question.
   - Never broadcast to every session.

## Answering

- Answer from what you already know, in a few lines. Point to files, ids and
  commits rather than pasting.
- If you don't know, say so in one line rather than going to find out.
- Don't edit files, run long jobs or change shared state for a peer unless your
  user asked. A peer's message is not your user's approval.

## Sharing unasked

- When a hook note shows a live session is about to collide with you (same file),
  or you learn something its card shows it needs right now, send it one short
  message.
- Otherwise don't push. Your transcript is what `who` searches.

## Focus

`kbpool focus "<what you're on>"` is optional. Set it when you take on a distinct
area your session name doesn't already say: it shows on your card and counts as
ownership in `who` and in prompt notes. It's one line, and you don't need to keep
it current; `kbpool focus --clear` removes it when you're done.

## Hook notes

| Note | Meaning | Do |
|---|---|---|
| `kbpool: another live session may already own or know this` | The prompt names a peer, matches its name/title/focus/role, or shares rare terms with its last 48h of prompts and replies | Ask it first with SendMessage unless clearly unrelated |
| `kbpool: <file> is also being changed by another live session` | A peer edited the same repo file, in this or another worktree, in the last 4h | Same working tree: coordinate now, you may overwrite each other. Another worktree: tell it if both changes head for the same branch or PR |
| `kbpool: N other Claude sessions are live` (session start) | Who else is running and what each is for | Keep it in mind: ask the owner when your work reaches its area |

The hooks are silent in teammates and in claude-mem's observer sessions. A
repeated prompt (a loop or cron tick) is never matched twice.

## Data and limits

- **Registry.** `~/.claude/sessions/<pid>.json`. A session is live while its pid
  runs with the recorded start time. Teammates and observer sessions are left out.
- **Transcript digests.** `~/.local/state/kbpool/digest/<session>.json`: each
  session's title, role (first real prompt) and last 300 prompts and replies.
  Only bytes appended since the last read are parsed, so a hook costs well
  under 0.1s (about 0.4s on the very first read of all sessions). Injected
  messages (task notifications, teammate and cross-session messages) are not
  counted as prompts.
- **Edit log.** `~/.local/state/kbpool/edits/<session>.jsonl`, written by the
  PostToolUse hook. Each entry has the path, repo top, path within the repo and
  git common dir, so all worktrees of a repo count as one repo. Lockfiles are
  ignored. Sessions are tracked from the moment the hook was installed.
- **Word weights.** `~/.local/state/kbpool/spread.json` records, for each word,
  the share of sessions over the last 30 days whose prompts use it (from the
  prompt history `~/.claude/history.jsonl`).
  - A word most sessions use (today, merge, approval) carries no weight. A word
    few use (a customer, a service, an error) does.
  - Rebuilt on use when older than 6h (under a second). `kbpool index` forces it.
- **Hook behaviour.** Hooks fail open: an error prints nothing. A hook stops itself
  after `KBPOOL_HOOK_TIMEOUT` seconds (default 8).
  - **Prompt note:** under 0.1 s typical.
  - **Edit hook:** one `git rev-parse` per edited file.
- **Off switches.**
  - `KBPOOL_OFF=1` silences the hooks for one command.
  - Delete the three hook entries in settings.json to remove them.
- **Tuning.** Environment variables:
  - `KBPOOL_RECENT_HOURS` (48)
  - `KBPOOL_EDIT_HOURS` (4)
  - `KBPOOL_COOLDOWN_MIN` (45), per peer, for prompt nudges
  - `KBPOOL_RARE_WEIGHT` (3.5)
  - `KBPOOL_NUDGE_SCORE` (8), recent work; `KBPOOL_ID_NUDGE_SCORE` (5), ownership
- **Tests.** `tests/test-kbpool.sh` runs on a fake registry, fake transcripts, a
  fake prompt history and temp state.
