#!/usr/bin/env bash
# One command for the whole first run: report, prepare, build, check, launch.
#
# It drives the scripts that already exist — gpu_bootstrap.sh, doctor.sh,
# status.sh — and never writes a copy of them. Regenerating a script at run time
# is how an earlier draft quietly replaced a working bootstrap with a weaker
# one, so this file only ever runs them.
#
#   ./openplay_master.sh                  # prepare, build, doctor, one-line status
#   ./openplay_master.sh --launch         # ... and start a session
#   ./openplay_master.sh --watch          # then poll ./status.sh until STREAM READY
#   ./openplay_master.sh --watch --interval 10 --timeout 300
#   ./openplay_master.sh --no-build --no-checks
#
# Exit code: 0 when the last step was happy (a ready stream, or no checks asked
# for), 1 when something still needs doing.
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
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"

WATCH_MODE=0
WATCH_INTERVAL=30
WATCH_TIMEOUT=300
RUN_BUILD=1
RUN_CHECKS=1
LAUNCH_SESSION=0
CARD=""

usage() {
  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$SELF"
}

step() { printf '\n=== %s ===\n' "$*"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --watch) WATCH_MODE=1; shift ;;
    --interval)
      if [ "$#" -lt 2 ]; then
        printf '%s\n' '--interval needs a number of seconds' >&2
        exit 2
      fi
      case "$2" in
        ''|*[!0-9]*)
          printf '%s\n' "--interval needs a number of seconds, not $2" >&2
          exit 2
          ;;
      esac
      WATCH_INTERVAL="$2"
      shift 2
      ;;
    --timeout)
      if [ "$#" -lt 2 ]; then
        printf '%s\n' '--timeout needs a number of seconds (0 waits forever)' >&2
        exit 2
      fi
      case "$2" in
        ''|*[!0-9]*)
          printf '%s\n' "--timeout needs a number of seconds, not $2" >&2
          exit 2
          ;;
      esac
      WATCH_TIMEOUT="$2"
      shift 2
      ;;
    --no-build) RUN_BUILD=0; shift ;;
    --no-checks) RUN_CHECKS=0; shift ;;
    --launch) LAUNCH_SESSION=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      printf 'unknown option: %s\n\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

require_scripts() {
  local missing=0 file
  for file in check-scripts.sh gpu_bootstrap.sh doctor.sh status.sh; do
    if [ ! -f "$file" ]; then
      printf '%s is missing. This driver runs the scripts; it does not recreate them.\n' "$file" >&2
      missing=1
    fi
  done
  if [ "$missing" = "1" ]; then
    printf 'Copy the whole openplay-cloud folder to the box.\n' >&2
  fi
  return "$missing"
}

phase_prepare() {
  step "1/4 scripts"
  if ! ./check-scripts.sh; then
    printf 'Stopping here: one of these files is not the one this repo ships.\n' >&2
    printf 'Copy the folder over this one again, then re-run.\n' >&2
    return 1
  fi

  if [ ! -f .env ] && [ -f .env.example ]; then
    cp .env.example .env &&
      printf 'created .env from .env.example (edit it for this box)\n'
  fi

  step "2/4 acceleration"
  DRY="$(./gpu_bootstrap.sh --dry-run 2>&1)"
  printf '%s\n' "$DRY" |
    grep -E 'render node|no /dev/dri|NVIDIA GPU detected|export (CARD_TYPE|RENDER_MODE|VIDEO_ENCODER)|will stream|VA-API|NVENC' |
    head -8
  CARD="$(printf '%s\n' "$DRY" | sed -n 's/^export CARD_TYPE="\(.*\)"/\1/p' | head -1)"

  if ! ./gpu_bootstrap.sh; then
    printf 'gpu_bootstrap reported a problem; carrying on so the checks can explain it.\n' >&2
  fi
  return 0
}

phase_build() {
  step "3/4 worker image"
  if [ "$RUN_BUILD" != "1" ]; then
    printf 'skipped (--no-build)\n'
    return 0
  fi
  if ! command -v docker >/dev/null 2>&1; then
    printf 'docker is not installed here, so nothing can be built yet\n' >&2
    return 1
  fi
  if [ "$CARD" = "nvidia-gpu" ]; then
    printf 'card is nvidia-gpu: building the GLX image (openplay/worker:latest)\n'
    docker build -f Dockerfile.worker -t openplay/worker:latest . || return 1
  else
    printf 'card is %s: building the EGL image the control plane will ask for\n' "${CARD:-unknown}"
    docker build -f Dockerfile.worker \
      --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 \
      -t openplay/worker-egl:latest . || return 1
  fi
}

phase_doctor() {
  step "4/4 doctor"
  if [ "$RUN_CHECKS" != "1" ]; then
    printf 'skipped (--no-checks)\n'
    return 0
  fi
  ./doctor.sh || printf 'doctor found problems; its "Do this next" list is above.\n'
  return 0
}

watch_status() {
  local line rc pause started elapsed
  started=$SECONDS
  while :; do
    line="$(./status.sh 2>/dev/null)"
    rc=$?
    printf '[%s] %s\n' "$(date +%H:%M:%S)" "${line:-status.sh printed nothing}"
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    elapsed=$((SECONDS - started))
    if [ "$WATCH_TIMEOUT" -gt 0 ] && [ "$elapsed" -ge "$WATCH_TIMEOUT" ]; then
      printf 'gave up after %ss; the last line above is still the next step.\n' "$elapsed" >&2
      return 1
    fi
    case "$line" in
      *"Steam is still starting"*) pause=60 ;;
      *) pause="$WATCH_INTERVAL" ;;
    esac
    if [ "$WATCH_TIMEOUT" -gt 0 ] && [ "$((elapsed + pause))" -gt "$WATCH_TIMEOUT" ]; then
      pause=$((WATCH_TIMEOUT - elapsed))
    fi
    sleep "$pause"
  done
}

require_scripts || exit 2

FAILED=0
if ! phase_prepare; then
  exit 1
fi
phase_build || FAILED=1
phase_doctor || FAILED=1

if [ "$LAUNCH_SESSION" = "1" ]; then
  step "launch"
  if ! ./gpu_bootstrap.sh --launch; then
    printf 'no session was started; ./status.sh names the next command.\n' >&2
    FAILED=1
  fi
fi

if [ "$WATCH_MODE" = "1" ]; then
  if [ "$WATCH_TIMEOUT" -gt 0 ]; then
    step "watching ./status.sh every ${WATCH_INTERVAL}s, up to ${WATCH_TIMEOUT}s (Ctrl-C to stop)"
  else
    step "watching ./status.sh every ${WATCH_INTERVAL}s (Ctrl-C to stop)"
  fi
  if ! watch_status; then
    FAILED=1
  fi
  RC=$([ "$FAILED" -eq 0 ] && echo 0 || echo 1)
elif [ "$RUN_CHECKS" = "1" ]; then
  step "status"
  ./status.sh
  RC=$?
else
  RC=$([ "$FAILED" -eq 0 ] && echo 0 || echo 1)
fi

if [ "$FAILED" -ne 0 ]; then
  RC=1
fi
exit "$RC"
