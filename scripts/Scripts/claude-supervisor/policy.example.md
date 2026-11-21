<!--
Standing policy for every Claude session. Added to each prompt by
~/Scripts/claude-supervisor/bin/policy-hook.sh, so an edit applies to running sessions
from their next prompt; no restart. Write rules as plain statements, one per line.
Comments like this one are ignored; an empty file adds nothing. Examples:

- Quota is tight until Sat 14 Nov 15:00: don't spawn teammates; keep replies short.
- Only one Docker-backed test run on this machine at a time; ask before starting one.
- Wrapping up for the day: commit work in progress to the branch, then stop.
-->
