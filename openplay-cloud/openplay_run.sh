#!/usr/bin/env bash
# Run the first-run sequence, and leave two files worth sending if it fails.
#
#   ./openplay_run.sh                # ./openplay_master.sh --launch
#   ./openplay_run.sh --build-both   # build the GLX and EGL images first
#   ./openplay_run.sh --no-checks    # anything else is passed to the master
#
# Everything it prints is kept, and on failure it writes build-tail.txt (the last
# 20 lines) and report.txt (the box digest) next to this script — those two are
# what to send. On success it writes nothing extra.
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

say() { printf '[openplay_run] %s\n' "$*"; }
warn() { printf '[openplay_run] %s\n' "$*" >&2; }

LOG="$(mktemp)" || { warn "could not create a temporary file"; exit 1; }
trap 'rm -f "$LOG"' EXIT INT TERM

BUILD_BOTH=0
MASTER_ARGS=()
for arg in "$@"; do
  case "$arg" in
    --build-both) BUILD_BOTH=1 ;;
    -h|--help)
      awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$HERE/$(basename "${BASH_SOURCE[0]}")"
      exit 0
      ;;
    *) MASTER_ARGS+=("$arg") ;;
  esac
done
if [ "${#MASTER_ARGS[@]}" -eq 0 ]; then
  MASTER_ARGS=(--launch)
fi

[ -x ./openplay_master.sh ] || {
  warn "openplay_master.sh is missing or not executable here"
  warn "run the setup file first, or: chmod +x openplay_master.sh"
  exit 2
}

if [ "$BUILD_BOTH" = "1" ]; then
  if ! command -v docker >/dev/null 2>&1; then
    warn "docker is missing, so there is nothing to build with"
    exit 1
  fi
  # The card decides which base image matters, so check it before spending
  # minutes on a build.
  if [ -x ./gpu_bootstrap.sh ]; then
    say "checking the GPU before building"
    ./gpu_bootstrap.sh --dry-run 2>&1 |
      grep -E 'render node|no /dev/dri|NVIDIA GPU detected|export (CARD_TYPE|RENDER_MODE|VIDEO_ENCODER)' ||
      warn "the GPU probe printed nothing unexpected; carrying on"
  else
    warn "gpu_bootstrap.sh is missing, so the GPU is not checked before building"
  fi

  say "building the GLX image (nvidia)"
  docker build -f Dockerfile.worker -t openplay/worker:latest . 2>&1 | tee -a "$LOG"
  if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    warn "the GLX image failed to build; the tail above says why"
    tail -n 20 "$LOG" >build-tail.txt 2>/dev/null
    warn "saved build-tail.txt"
    exit 1
  fi
  say "building the EGL image (drm and software)"
  docker build -f Dockerfile.worker \
    --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 \
    -t openplay/worker-egl:latest . 2>&1 | tee -a "$LOG"
  if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    warn "the EGL image failed to build; the tail above says why"
    tail -n 20 "$LOG" >build-tail.txt 2>/dev/null
    warn "saved build-tail.txt"
    exit 1
  fi
fi

say "running ./openplay_master.sh ${MASTER_ARGS[*]}"
./openplay_master.sh "${MASTER_ARGS[@]}" 2>&1 | tee -a "$LOG"
rc="${PIPESTATUS[0]}"

if [ "$rc" -eq 0 ]; then
  exit 0
fi

warn "the master exited $rc"
tail -n 20 "$LOG" >build-tail.txt 2>/dev/null || warn "could not write build-tail.txt"
if [ -x ./report.sh ]; then
  # report.sh exits 1 whenever the box still needs work, which is not a failure
  # to write the file: judge it by whether anything was written.
  ./report.sh >report.txt 2>&1
  if [ -s report.txt ]; then
    warn "saved build-tail.txt and report.txt — send those two"
  else
    warn "report.sh wrote nothing; saved build-tail.txt only"
  fi
else
  warn "report.sh is missing; saved build-tail.txt only"
fi
exit 1
