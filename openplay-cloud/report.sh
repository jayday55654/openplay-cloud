#!/usr/bin/env bash
# One short block to send when something on the box does not work.
#
# Read-only: it inspects, and neither installs nor builds nor stops anything.
# The single exception is the last section, which comes from ./status.sh — that
# script applies safe .env fixes by design, which is exactly why its one line is
# the useful one. Skip that section with REPORT_SKIP_STATUS=1.
#
#   ./report.sh                 # about 30 lines
#   ./report.sh > report.txt    # or attach/print the file
set -u

# --- refuse to run a corrupted copy ------------------------------------------
# A pasted copy can arrive cut short, or with its logical OR turned into literal
# text; that second shape still parses, so it would run and quietly misbehave.
_OPENPLAY_SELF="${BASH_SOURCE[0]:-}"
if [ -n "$_OPENPLAY_SELF" ]; then
  if [ -r "$_OPENPLAY_SELF" ]; then
    if grep -qE '\\[v]ert|&am[p];|&#12[4]|&g[t];|&l[t];|&quo[t];|&#3[9];' "$_OPENPLAY_SELF" 2>/dev/null; then
      printf '%s: corrupt copy (mangled operators); nothing was changed.\n' "${0##*/}" >&2
      printf 'Copy the file again instead of pasting it, then run ./check-scripts.sh\n' >&2
      exit 78
    fi
    _openplay_parse="$(bash -n "$_OPENPLAY_SELF" 2>&1)"
    _openplay_rc=$?
    # A copy cut inside a here-document is only a *warning* to bash, and the
    # rest of the file is swallowed with it: the script would do nothing and
    # still exit 0. Any output at all means the file did not end as intended.
    if [ "$_openplay_rc" -ne 0 ] || [ -n "$_openplay_parse" ]; then
      printf '%s: corrupt copy (syntax error or cut short); nothing was changed.\n' "${0##*/}" >&2
      printf 'Copy the file again instead of pasting it, then run ./check-scripts.sh\n' >&2
      exit 78
    fi
  fi
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE" || exit 1

DOCKER_BIN="${DOCKER_BIN:-docker}"
rule() { printf '\n-- %s\n' "$*"; }
with_timeout() { # $1 = seconds, rest = command
  local seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then timeout "$seconds" "$@"; else "$@"; fi
}

env_get() {
  [ -f .env ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" .env 2>/dev/null |
    tail -1 | sed 's/[[:space:]]*#.*$//' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -d '"'
}

rule "host"
printf 'kernel:     %s\n' "$(uname -sr)"
printf 'uptime:     %s\n' "$(uptime | sed 's/^ *//')"
printf 'docker:     %s\n' "$(command -v "$DOCKER_BIN" || echo missing)"
printf 'nvidia-smi: %s\n' "$(command -v nvidia-smi || echo missing)"
printf 'dri nodes:  %s\n' "$(ls /dev/dri 2>/dev/null | tr '\n' ' ' || true)"
printf 'disk free:  %s\n' "$(df -h . 2>/dev/null | awk 'NR==2 {print $4}')"

rule "scripts"
if [ -x ./check-scripts.sh ]; then
  ./check-scripts.sh 2>&1 | tail -2
else
  printf 'check-scripts.sh is missing\n'
fi

rule "acceleration"
if [ -x ./gpu_bootstrap.sh ]; then
  with_timeout 30 ./gpu_bootstrap.sh --dry-run 2>&1 |
    grep -E 'render node|no /dev/dri|export CARD_TYPE|export RENDER_MODE|export VIDEO_ENCODER|will stream|VA-API' |
    head -8
  printf '(.env WORKER_GPU_MODE=%s)\n' "$(env_get WORKER_GPU_MODE || true)" | sed 's/=)/=unset)/'
else
  printf 'gpu_bootstrap.sh is missing\n'
fi

rule "worker images"
IMAGE_GLX="$(env_get CLOUD_WORKER_IMAGE)"
IMAGE_GLX="${IMAGE_GLX:-openplay/worker:latest}"
IMAGE_EGL="$(env_get CLOUD_WORKER_IMAGE_EGL)"
IMAGE_EGL="${IMAGE_EGL:-openplay/worker-egl:latest}"
FIRST_IMAGE=""
for image in "$IMAGE_GLX" "$IMAGE_EGL"; do
  if command -v "$DOCKER_BIN" >/dev/null 2>&1 && "$DOCKER_BIN" image inspect "$image" >/dev/null 2>&1; then
    printf '%s: present\n' "$image"
    [ -n "$FIRST_IMAGE" ] || FIRST_IMAGE="$image"
  else
    printf '%s: MISSING\n' "$image"
  fi
done
if [ -n "$FIRST_IMAGE" ]; then
  "$DOCKER_BIN" run --rm --entrypoint cat "$FIRST_IMAGE" \
    /usr/local/share/openplay/render-packages.txt 2>/dev/null |
    grep -E '^(installed|missing|lavapipe_icd)=' | sed 's/^/  /'
fi

rule "containers"
if command -v "$DOCKER_BIN" >/dev/null 2>&1; then
  "$DOCKER_BIN" ps -a --filter name=openplay- --format '{{.Names}}  {{.Status}}' 2>/dev/null | head -5
  CONTROL_LOG="$("$DOCKER_BIN" logs --tail 6 openplay-control-plane 2>&1 | tail -3)"
  [ -n "$CONTROL_LOG" ] && printf '%s\n' "$CONTROL_LOG" | sed 's/^/  control: /'
else
  printf 'docker is not available here\n'
fi

rule "worker"
# The worker, by its label: openplay-control-plane sorts before every
# openplay-<session> container, so a name filter with head -1 picks the control
# plane and reports its logs as if they were the session's.
WORKER="$("$DOCKER_BIN" ps --filter label=openplay.session --format '{{.Names}}' 2>/dev/null | head -1)"
[ -n "$WORKER" ] || WORKER="$("$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null |
  grep -E '^openplay-[0-9a-f]{12}$' | head -1 || true)"
# A session container is always openplay-<12 hex chars>: never the control plane.
printf '%s' "$WORKER" | grep -qE '^openplay-[0-9a-f]{12}$' || WORKER=""
if [ -n "$WORKER" ]; then
  printf 'worker: %s\n' "$WORKER"
  ENCODER="$("$DOCKER_BIN" inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$WORKER" 2>/dev/null |
    grep '^SELKIES_ENCODER=' | head -1 || true)"
  # No apostrophe inside ${VAR:-...}: bash treats it as an unterminated quote.
  printf '  %s\n' "${ENCODER:-SELKIES_ENCODER: unset, the image default applies}"
  "$DOCKER_BIN" exec "$WORKER" python3 -c 'import pixelflux; print(pixelflux.SOFTWARE_ENCODERS)' 2>/dev/null |
    sed 's/^/  software encoders: /' || true
  "$DOCKER_BIN" exec "$WORKER" tail -6 /tmp/openplay-steam.log 2>/dev/null | sed 's/^/  /'
else
  printf 'no worker container running\n'
fi

rule "doctor"
if [ -x ./doctor.sh ]; then
  # One run: the audit costs ~20s and it must not run twice.
  DOCTOR_OUT="$(with_timeout 120 ./doctor.sh 2>&1 || true)"
  printf '%s\n' "$DOCTOR_OUT" | grep -E '^\[FAIL\]|^\[WARN\]|^=== Summary' | head -10
  printf '%s\n' "$DOCTOR_OUT" | sed -n '/^Do this next:/,$p' | head -6
else
  printf 'doctor.sh is missing\n'
fi

if [ "${REPORT_SKIP_STATUS:-0}" != "1" ] && [ -x ./status.sh ]; then
  rule "status (applies safe .env fixes by design)"
  with_timeout 120 ./status.sh 2>/dev/null
fi
