---
name: pin
description: Run the given prompt as a normal request, and when the reply ends pin the whole turn (prompt, tool calls and reply) to a tmux pane above the session, as C-g C-p does. Use only when the user types /pin.
disable-model-invocation: true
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
