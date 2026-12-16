---
name: pin
description: Run the given prompt as a normal request, and when the reply ends pin the whole turn (prompt, tool calls and reply) to a tmux pane on the right of the session (later pins stack below the first), as C-g C-p does. Use when the user types /pin, or asks in words to pin a reply, questions or this turn to a pane ("pin those questions", "pin that").
argument-hint: "[prompt]  (none: pin the previous reply)"
---

# pin

The `pin-on-explain` hook does the pinning: a prompt starting with `/pin` leaves a
marker, and when this turn ends it opens the pane. The skill only has to make sure
the turn is handled normally.

- **With a prompt** (`$ARGUMENTS`): treat `$ARGUMENTS` exactly as if the user had
  sent it without `/pin`, and do it in full, with the tools, skills and rules that
  request would normally get. Don't mention pinning, and don't change the format
  of the answer for the pane.
- **Without a prompt:** the previous turn is pinned. Reply with just `Pinned.`

## When the user asks in words (no `/pin` typed)

The hook only sees prompts that start with `/pin`, so ask for the pin yourself:

    ~/.claude/scripts/pin-on-explain request N

- `N=1` pins the previous reply as it is ("pin those questions", "pin that"):
  then reply with just `Pinned.`
- `N=0` pins this turn's reply, for when the user wants something new written
  and pinned: run the command, then write the reply as usual.

The pane opens when the turn ends. If the command fails (no session id, or
not inside tmux), say so and suggest typing `/pin`.
