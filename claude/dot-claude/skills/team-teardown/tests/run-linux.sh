#!/usr/bin/env bash
# run-linux.sh — run all seven agent-team-lifecycle test suites on real Linux,
#   inside a throwaway container, so the "this works on Linux too" claim is
#   tested rather than asserted.
#
#   Builds a minimal debian:stable-slim image (bash, procps, jq, git, python3
#   — python3 is needed for the zombie-state fixture in test-reap.sh, which
#   would otherwise silently skip on an image that lacks it), then runs the
#   seven suites inside a container from that image, as a non-root user.
#
#   Two deliberate layout choices, both load-bearing, not incidental:
#
#   1. Non-root. test-reap.sh's T4 (an unreadable ~/.claude/sessions via
#      chmod 000) is meaningless as root: root bypasses Unix permission bits
#      entirely, so the directory stays readable and the test's premise
#      never holds, regardless of platform. A dedicated "tester" user makes
#      the permission fixtures mean the same thing here as they do on the
#      host.
#   2. Mounted at $HOME/.claude/skills/<name>, not an arbitrary /repo path.
#      session-end.sh resolves its reaper via a bare
#      "$HOME/.claude/skills/team-teardown/scripts/reap-teammates.sh" (no
#      env override, unlike session-start.sh's REAPER indirection — a
#      deliberate asymmetry: session-end's suite always exercises the real
#      production reaper, under a fake empty process table, rather than a
#      stub). On the real dev machine this resolves correctly by construction
#      because $HOME/.claude IS the repo. Mounting anywhere else would make
#      session-end.sh silently fail to find its reaper (exit 127 from the
#      shell, swallowed by the hook's unconditional exit 0) — a container
#      mount-path artifact, not a genuine platform difference, since a real
#      Linux Claude Code install lays out ~/.claude the same way macOS does.
#
#   Safety: only the two skill directories under test are bind-mounted, both
#   read-only (:ro) — never the user's whole ~/.claude (sessions, transcripts,
#   telemetry, credentials in settings.json). A read-only mount plus the
#   container's own writable /tmp for test scratch space means a run of this
#   script cannot mutate the user's real config, and the suites' fixtures
#   (fake `ps`, fake REAP_SESSIONS_DIR, etc.) never touch the real process
#   table regardless of host or container.
#
#   Usage: tests/run-linux.sh
#   Requires: a running Docker daemon.
#   Exit: 0 all seven suites passed · 2 one or more suites failed ·
#         1 docker missing/unreachable, or an expected directory missing
#         (these are the only cases this script exits explicitly). A
#         `docker build` failure instead aborts the script under `set -e`
#         with WHATEVER exit status `docker build` itself returned, which is
#         not guaranteed to be 1 -- don't treat a nonzero, non-2 exit as
#         necessarily "docker unavailable."
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"                  # .../tests -> .../team-teardown -> .../skills -> repo root
TEARDOWN_DIR="$ROOT/skills/team-teardown"
DISPATCH_DIR="$ROOT/skills/team-dispatch"
IMAGE_TAG="agent-team-lifecycle-linux-tests"
CONTAINER_HOME="/home/tester"

for d in "$TEARDOWN_DIR" "$DISPATCH_DIR"; do
  [ -d "$d" ] || { printf 'run-linux: expected directory missing: %s\n' "$d" >&2; exit 1; }
done

if ! command -v docker >/dev/null 2>&1; then
  printf 'run-linux: docker not found on PATH -- cannot verify Linux behavior\n' >&2
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  printf 'run-linux: docker daemon not reachable -- is Docker running?\n' >&2
  exit 1
fi

printf 'run-linux: building %s ...\n' "$IMAGE_TAG"
docker build -t "$IMAGE_TAG" - >/dev/null <<DOCKERFILE
FROM debian:stable-slim
RUN apt-get update \\
 && apt-get install -y --no-install-recommends \\
      bash procps jq git python3 ca-certificates \\
 && rm -rf /var/lib/apt/lists/* \\
 && useradd -m -s /bin/bash -d $CONTAINER_HOME tester
USER tester
WORKDIR $CONTAINER_HOME
DOCKERFILE

printf 'run-linux: bash / procps / jq versions in the image:\n'
docker run --rm "$IMAGE_TAG" bash -c \
  'bash --version | head -1; dpkg -s procps | grep -E "^(Package|Version):"; jq --version; cat /etc/debian_version; id'

# The inner runner: executes all seven suites, never stopping at the first
# failure (so one broken suite doesn't hide the others' results), and
# reports a per-suite pass/fail plus a combined exit status.
INNER='
set -uo pipefail
overall=0
declare -a suites=(
  "'"$CONTAINER_HOME"'/.claude/skills/team-teardown/tests/test-reap.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-teardown/tests/test-roster.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-teardown/tests/test-team-state.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-teardown/tests/test-session-end.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-teardown/tests/test-spawn-gate.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-dispatch/tests/test-session-start.sh"
  "'"$CONTAINER_HOME"'/.claude/skills/team-dispatch/tests/test-dispatch-nudge.sh"
)
for s in "${suites[@]}"; do
  printf "\n=== %s ===\n" "$s"
  if ! bash "$s"; then
    overall=1
  fi
done
exit "$overall"
'

set +e
docker run --rm \
  -v "$TEARDOWN_DIR:$CONTAINER_HOME/.claude/skills/team-teardown:ro" \
  -v "$DISPATCH_DIR:$CONTAINER_HOME/.claude/skills/team-dispatch:ro" \
  "$IMAGE_TAG" bash -c "$INNER"
rc=$?
set -e

if [ "$rc" -eq 0 ]; then
  printf '\nrun-linux: all seven suites passed on Linux (%s)\n' "$IMAGE_TAG"
  exit 0
else
  printf '\nrun-linux: at least one suite failed on Linux -- see output above\n' >&2
  exit 2
fi
