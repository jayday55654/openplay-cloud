#!/usr/bin/env bash
# One line, on the GPU box: "STREAM READY" or the exact command to run next.
#
# Before it reports a blocker it applies the safe fixes itself — the same .env
# repairs as `./doctor.sh --fix` (WORKER_SHM, PUBLIC_HOST_IP, WORKER_GPU_IDS,
# WORKER_VIDEO_PORT, MAX_SESSIONS) — and restarts a control plane that has
# stopped answering. Then it re-checks once and prints the single line.
#
# It does not take the heavy or privileged steps on its own; those still print
# as RUN: sudo driver/Docker installs, the worker image build, and starting a
# GPU session. Fix output goes to /tmp/openplay-status-fix.log.
#
# Usage:
#   ./status.sh                 # uses .env and TOKEN=demo-user-1
#   TOKEN=alice ./status.sh     # another player's session
#
# Exit code: 0 when streamable, 1 when something still needs doing.
#
# Overridable for testing: ENV_FILE, DOCKER_BIN, CONTROL_PORT, DOCTOR_SCRIPT,
# STATUS_FIX_LOG, STATUS_FIX_TIMEOUT.
# --- refuse to run a corrupted copy ------------------------------------------
# A pasted copy can arrive cut short, or with its logical OR turned into literal
# text; that second shape still parses, so it would run and quietly misbehave.
# Both are rejected here, before anything is installed or written. The bracket
# in the pattern keeps this check from matching its own source.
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

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE" || exit 1
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"

DOCKER_BIN="${DOCKER_BIN:-docker}"
CONTROL_PORT="${CONTROL_PORT:-8000}"
TOKEN="${TOKEN:-demo-user-1}"
BASE="http://127.0.0.1:${CONTROL_PORT}"
ENV_FILE="${ENV_FILE:-$HERE/.env}"
DOCTOR="${DOCTOR_SCRIPT:-$HERE/doctor.sh}"
FIXLOG="${STATUS_FIX_LOG:-/tmp/openplay-status-fix.log}"
# STATUS_FIXED=1 marks the single re-check after the fixes, so it never loops.
FIXED="${STATUS_FIXED:-0}"
FIXED_WORKER="${STATUS_FIXED_WORKER:-0}"
FIX_TRIED=0

env_get() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$ENV_FILE" 2>/dev/null |
    tail -1 | sed 's/[[:space:]]*#.*$//' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -d '"'
}

run() { echo "RUN: $1"; exit 1; }
ready() { echo "STREAM READY — $1"; exit 0; }

shm_mb() {
  local value="${1%[gGmM]}" unit="${1: -1}"
  case "$unit" in
    g|G) echo $((value * 1024)) ;;
    m|M) echo "$value" ;;
    *) echo 0 ;;
  esac
}

json_num() { # $1=json $2=key
  printf '%s' "$1" | grep -oE "\"$2\": *[0-9]+" | grep -oE '[0-9]+' | head -1
}

json_str() { # $1=json $2=key
  printf '%s' "$1" | sed -n "s/.*\"$2\": *\"\([^\"]*\)\".*/\1/p" | head -1
}

with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "${STATUS_FIX_TIMEOUT:-180}" "$@"
  else
    "$@"
  fi
}

# Settings the running worker reads at start: after those change, the session
# in progress still has the old values, so it has to be started again.
worker_setting_fixed() {
  [ -f "$FIXLOG" ] || return 1
  grep -qE 'fixed: (WORKER_SHM|WORKER_VIDEO_PORT|WORKER_GPU_IDS|WORKER_GPU_MODE)=' "$FIXLOG"
}

session_restart_cmd() {
  echo "curl -s -X POST $BASE/api/session/stop -H 'Authorization: Bearer $TOKEN' && curl -s -X POST $BASE/api/session/start -H 'Authorization: Bearer $TOKEN' -H 'Content-Type: application/json' -d '{\"profile\":\"wifi\"}'"
}

wait_control_plane() {
  # A fix may have (re)started the container; give it a moment before asking again.
  command -v curl >/dev/null 2>&1 || return 0
  "$DOCKER_BIN" ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'openplay-control-plane' || return 0
  local i
  for i in $(seq 1 30); do
    curl -sf --max-time 2 "$BASE/api/health" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 0
}

recheck() {
  exec env STATUS_FIXED=1 STATUS_FIXED_WORKER="$FIXED_WORKER" \
    ENV_FILE="$ENV_FILE" STATUS_FIX_LOG="$FIXLOG" DOCTOR_SCRIPT="$DOCTOR" \
    "$SELF"
}

# try_fix <reason> <doctor|compose|compose-force> <command to print>
# Applies the safe fix once, waits for the control plane, then re-runs the whole
# check. If a fix cannot be applied (or was already tried), prints the command
# to run by hand instead.
try_fix() {
  local reason="$1" kind="$2" manual="$3"
  if [ "$FIXED" = "1" ] || [ "$FIX_TRIED" = "1" ]; then
    run "$manual"
  fi
  case "$kind" in
    doctor) [ -f "$DOCTOR" ] || run "$manual" ;;
    compose*) command -v "$DOCKER_BIN" >/dev/null 2>&1 || run "$manual" ;;
  esac

  FIX_TRIED=1
  printf 'status.sh: %s — applying the safe fixes, then re-checking (log: %s)\n' \
    "$reason" "$FIXLOG" >&2
  if ! : >"$FIXLOG" 2>/dev/null; then FIXLOG=/dev/null; fi

  case "$kind" in
    doctor)
      with_timeout "$DOCTOR" "$ENV_FILE" --fix >>"$FIXLOG" 2>&1
      worker_setting_fixed && FIXED_WORKER=1
      ;;
    compose)
      with_timeout "$DOCKER_BIN" compose -f "$HERE/docker-compose.yml" up -d control-plane \
        >>"$FIXLOG" 2>&1
      ;;
    compose-force)
      with_timeout "$DOCKER_BIN" compose -f "$HERE/docker-compose.yml" up -d --force-recreate control-plane \
        >>"$FIXLOG" 2>&1
      ;;
  esac
  wait_control_plane
  recheck
}

# 1. Acceleration ---------------------------------------------------------
GPUS="$(env_get WORKER_GPUS)"
GPUS="${GPUS:-1}"
MODE="$(env_get WORKER_GPU_MODE)"
MODE="${MODE:-auto}"
DRM_DIR="$(env_get DRM_DEVICE_DIR)"
DRM_DIR="${DRM_DIR:-/dev/dri}"
HAS_NVIDIA=0
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L 2>/dev/null | grep -q 'GPU 0'; then
  HAS_NVIDIA=1
fi
HAS_DRM=0
if [ -d "$DRM_DIR" ] && ls "$DRM_DIR" 2>/dev/null | grep -qE '^(renderD|card)[0-9]+$'; then
  HAS_DRM=1
fi
case "$MODE" in
  nvidia|drm|software) ;;
  *)
    if [ "$HAS_NVIDIA" = "1" ] && [ "$GPUS" -gt 0 ] 2>/dev/null; then
      MODE=nvidia
    elif [ "$HAS_DRM" = "1" ]; then
      MODE=drm
    else
      MODE=software
    fi
    ;;
esac
ACCEL=""
case "$MODE" in
  drm) ACCEL=", Mesa GPU via /dev/dri" ;;
  software) ACCEL=", software rendering on the CPU" ;;
esac

if [ "$MODE" = "nvidia" ]; then
  command -v nvidia-smi >/dev/null 2>&1 ||
    run "sudo ubuntu-drivers autoinstall && sudo reboot"
  [ "$HAS_NVIDIA" = "1" ] ||
    run "lsmod | grep nvidia   # GPU not responding: check the driver and PCIe passthrough"
elif [ "$MODE" = "drm" ] && [ "$HAS_DRM" != "1" ]; then
  run "ls -l $DRM_DIR   # WORKER_GPU_MODE=drm needs a renderD* node"
fi

# 2. Docker, compose, NVIDIA runtime --------------------------------------
command -v "$DOCKER_BIN" >/dev/null 2>&1 ||
  run "sudo apt-get install -y docker.io docker-compose-plugin"
"$DOCKER_BIN" info >/dev/null 2>&1 ||
  run "sudo systemctl start docker"
"$DOCKER_BIN" compose version >/dev/null 2>&1 ||
  run "sudo apt-get install -y docker-compose-plugin"
if [ "$MODE" = "nvidia" ]; then
  RUNTIMES="$("$DOCKER_BIN" info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null)"
  printf '%s' "$RUNTIMES" | grep -qw nvidia ||
    run "sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
fi

# 3. Worker image ---------------------------------------------------------
if [ "$MODE" = "nvidia" ]; then
  IMAGE="$(env_get CLOUD_WORKER_IMAGE)"
  IMAGE="${IMAGE:-openplay/worker:latest}"
  BUILD="docker build -f Dockerfile.worker -t $IMAGE ."
else
  IMAGE="$(env_get CLOUD_WORKER_IMAGE_EGL)"
  IMAGE="${IMAGE:-openplay/worker-egl:latest}"
  BUILD="docker build -f Dockerfile.worker --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 -t $IMAGE ."
fi
"$DOCKER_BIN" image inspect "$IMAGE" >/dev/null 2>&1 || run "$BUILD"

# 4. Settings -------------------------------------------------------------
[ -f "$ENV_FILE" ] || run "./capture-first-session.sh"

SHM="$(env_get WORKER_SHM)"
SHM="${SHM:-2g}"
SHM_MB="$(shm_mb "$SHM")"
if [ "$SHM_MB" -gt 0 ] && [ "$SHM_MB" -lt 2048 ]; then
  try_fix "WORKER_SHM=$SHM is below 2g" doctor \
    "./doctor.sh --fix   # WORKER_SHM=$SHM is below 2g"
fi

IP="$(env_get PUBLIC_HOST_IP)"
case "$IP" in
  ""|127.0.0.1|localhost)
    try_fix "PUBLIC_HOST_IP is ${IP:-empty}, which the phone cannot reach" doctor \
      "./doctor.sh --fix   # PUBLIC_HOST_IP is unreachable"
    ;;
esac

# 5. Control plane --------------------------------------------------------
# compose reads .env as a required env_file, so a fresh copy without one cannot
# start the control plane at all.
if [ ! -f .env ] && [ -f .env.example ]; then
  cp .env.example .env 2>/dev/null || :
fi
command -v curl >/dev/null 2>&1 ||
  run "sudo apt-get install -y curl"
HEALTH="$(curl -sf --max-time 3 "$BASE/api/health" 2>/dev/null)"
if [ -z "$HEALTH" ]; then
  if "$DOCKER_BIN" ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'openplay-control-plane'; then
    try_fix "the control plane is not answering on :$CONTROL_PORT" compose-force \
      "docker compose up -d --force-recreate control-plane"
  fi
  try_fix "the control plane is not running" compose \
    "docker compose up -d control-plane"
fi
if printf '%s' "$HEALTH" | grep -q '"docker": *false'; then
  run "docker logs openplay-control-plane 2>&1 | tail -20"
fi

FREE="$(json_num "$HEALTH" free_gpus)"
ACTIVE="$(json_num "$HEALTH" active_sessions)"
if [ "$MODE" = "nvidia" ] && [ "$GPUS" -gt 0 ] 2>/dev/null && [ "${FREE:-1}" -eq 0 ] && [ "${ACTIVE:-0}" -eq 0 ]; then
  try_fix "the control plane sees no GPUs" doctor \
    "./doctor.sh --fix   # the control plane sees no GPUs"
fi

# 6. Session and worker ---------------------------------------------------
SESSION="$(curl -s --max-time 3 -H "Authorization: Bearer $TOKEN" "$BASE/api/session" 2>/dev/null)"
if ! printf '%s' "$SESSION" | grep -q '"active": *true'; then
  run "$(session_restart_cmd)"
fi

STREAM_URL="$(json_str "$SESSION" stream_url)"
SESSION_ID="$(json_str "$SESSION" session_id)"
CONTAINER="openplay-${SESSION_ID:0:12}"

RUNNING="$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | tr -d '\n')"
if [ "$RUNNING" != "true" ]; then
  run "$(session_restart_cmd)"
fi

if "$DOCKER_BIN" exec "$CONTAINER" sh -c 'pgrep -x steam >/dev/null 2>&1 || pgrep -x steamwebhelper >/dev/null 2>&1' 2>/dev/null; then
  # Fixes like WORKER_SHM or WORKER_VIDEO_PORT only reach a newly started worker.
  if [ "$FIXED_WORKER" = "1" ]; then
    run "$(session_restart_cmd)   # the fixed settings apply to a new session"
  fi
  ready "open ${STREAM_URL:-$BASE} — login ubuntu, password in the app${ACCEL}"
fi

# Steam is not up yet: distinguish "still starting" from "gave up".
STARTED="$("$DOCKER_BIN" inspect -f '{{.State.StartedAt}}' "$CONTAINER" 2>/dev/null | tr -d '\n')"
AGE=999
if [ -n "$STARTED" ]; then
  START_EPOCH="$(date -d "$STARTED" +%s 2>/dev/null || echo 0)"
  [ "$START_EPOCH" -gt 0 ] 2>/dev/null && AGE=$(( $(date +%s) - START_EPOCH ))
fi
if [ "$AGE" -lt 180 ]; then
  run "sleep 60 && ./status.sh   # Steam is still starting"
fi

run "docker restart $CONTAINER && sleep 45 && ./status.sh"
