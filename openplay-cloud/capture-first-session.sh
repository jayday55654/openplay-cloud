#!/usr/bin/env bash
# Captures everything needed to triage the first real session on a GPU box:
#
#   1. builds the worker image and proves Steam, Chrome and Firefox are inside it;
#   2. runs ./doctor.sh in full;
#   3. starts a test session and dumps the launcher log, the worker log and the
#      control-plane log.
#
# Usage:  ./capture-first-session.sh [env-file]
# Output: first-session-<timestamp>.log next to this script (nothing is hidden:
#         the same lines are printed to the terminal).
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

ENV_FILE="${1:-.env}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="$HERE/first-session-$STAMP.log"
TOKEN="first-session-test"
WORKER_IMAGE="${CLOUD_WORKER_IMAGE:-openplay/worker:latest}"
BASE_IMAGE="ghcr.io/selkies-project/selkies-glx-desktop:26.04"
EGL_IMAGE="${CLOUD_WORKER_IMAGE_EGL:-openplay/worker-egl:latest}"
EGL_BASE_IMAGE="ghcr.io/selkies-project/selkies-egl-desktop:26.04"
CONTROL_URL="http://127.0.0.1:8000"

exec > >(tee "$OUT") 2>&1
trap 'printf "\nSaved to %s\n" "$OUT"' EXIT

step() { printf '\n========== %s ==========\n' "$*"; }
say() { printf '%s\n' "$*"; }

step "0. Host"
date -u
uname -a
say "docker:     $(command -v docker || echo MISSING)"
say "nvidia-smi: $(command -v nvidia-smi || echo MISSING)"
say "compose:    $(docker compose version 2>/dev/null || docker-compose --version 2>/dev/null || echo MISSING)"

if ! command -v docker >/dev/null 2>&1; then
  say ""
  say "Docker is required for this capture. Install Docker plus the NVIDIA Container"
  say "Toolkit, then run this script again on the GPU box."
  exit 2
fi
HAS_NVIDIA=0
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L 2>/dev/null | grep -q 'GPU 0'; then
  HAS_NVIDIA=1
  nvidia-smi -L || true
else
  say "nvidia-smi is missing or shows no GPU: this host falls back to /dev/dri or software."
fi
say "DRM nodes:  $(ls /dev/dri 2>/dev/null | tr '\n' ' ' || true)"

MODE="${WORKER_GPU_MODE:-auto}"
case "$MODE" in
  nvidia|drm|software) ;;
  *)
    if [ "$HAS_NVIDIA" = "1" ] && [ "${WORKER_GPUS:-1}" -gt 0 ] 2>/dev/null; then
      MODE=nvidia
    elif ls /dev/dri 2>/dev/null | grep -qE '^(renderD|card)[0-9]+$'; then
      MODE=drm
    else
      MODE=software
    fi
    ;;
esac
say "Acceleration: $MODE"
if [ "$MODE" = "nvidia" ]; then
  BUILD_IMAGE="$WORKER_IMAGE"
  BUILD_BASE="$BASE_IMAGE"
  BUILD_ARGS=""
else
  BUILD_IMAGE="$EGL_IMAGE"
  BUILD_BASE="$EGL_BASE_IMAGE"
  BUILD_ARGS="--build-arg BASE_IMAGE=$EGL_BASE_IMAGE"
fi

if docker compose version >/dev/null 2>&1; then
  COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE="docker-compose"
else
  say "docker compose is required; install the compose plugin and re-run."
  exit 2
fi

set_env() { # $1=key $2=value, updating .env in place
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  if grep -qE "^[#[:space:]]*${key}=" .env; then
    sed "s|^[#[:space:]]*${key}=.*|${key}=${value}|" .env >"$tmp"
  else
    cp .env "$tmp"
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
  fi
  mv "$tmp" .env
}

prepare_env() {
  if [ ! -f .env ]; then
    cp .env.example .env
    say "Created .env from .env.example."
  fi

  local current ip ids configured
  current="$(sed -n 's/^PUBLIC_HOST_IP=//p' .env | tail -1 | tr -d '"')"
  if [ -z "$current" ] || [ "$current" = "127.0.0.1" ] || [ "$current" = "localhost" ]; then
    ip="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)"
    [ -z "$ip" ] && ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    if [ -n "$ip" ]; then
      set_env PUBLIC_HOST_IP "$ip"
      say "PUBLIC_HOST_IP=$ip (detected LAN address; change it if players use another one)"
    fi
  else
    say "PUBLIC_HOST_IP=$current"
  fi

  if [ "$MODE" = "nvidia" ] && command -v nvidia-smi >/dev/null 2>&1; then
    ids="$(nvidia-smi --query-gpu=uuid --format=csv,noheader 2>/dev/null | paste -sd, -)"
    configured="$(sed -n 's/^WORKER_GPU_IDS=//p' .env | tail -1)"
    if [ -n "$ids" ] && [ -z "$configured" ]; then
      set_env WORKER_GPU_IDS "$ids"
      say "WORKER_GPU_IDS=$ids (from nvidia-smi, needed by the containerised control plane)"
    fi
  fi
}

prepare_env

step "1. Worker image ($BUILD_IMAGE, $MODE acceleration)"
say "Base: $BUILD_BASE"
docker pull "$BUILD_BASE" || say "WARNING: pull failed; the build will try again"
say "Building..."
# shellcheck disable=SC2086
if ! docker build -f Dockerfile.worker $BUILD_ARGS -t "$BUILD_IMAGE" .; then
  say "ERROR: image build failed. Read the first error above."
  exit 3
fi

say ""
say "Checking the tools this project needs inside the image:"
docker run --rm --entrypoint /bin/bash "$BUILD_IMAGE" -lc '
  for b in steam google-chrome google-chrome-stable firefox; do
    found="$(command -v "$b" 2>/dev/null || true)"
    printf "  %-22s %s\n" "$b" "${found:-NOT FOUND}"
  done
  if command -v steam >/dev/null 2>&1; then
    printf "  steam --version: "
    timeout 20 steam --version 2>/dev/null | head -3 || echo "(no output)"
  fi
  printf "  fallback page:  "
  test -f /usr/local/share/openplay/session-error.html && echo present || echo "MISSING"
' || say "WARNING: could not inspect the image"

say ""
say "Software rendering, for the CPU path and 32-bit Steam/DXVK:"
docker run --rm --entrypoint /bin/bash "$BUILD_IMAGE" -lc '
  for f in /usr/share/vulkan/icd.d/lvp_icd.x86_64.json /usr/share/vulkan/icd.d/lvp_icd.i686.json; do
    printf "  %-48s %s\n" "$f" "$([ -f "$f" ] && echo present || echo MISSING)"
  done
  printf "  %-48s %s\n" "32-bit Mesa DRI drivers" "$(ls /usr/lib/i386-linux-gnu/dri/ >/dev/null 2>&1 && echo present || echo MISSING)"
' || say "WARNING: could not inspect the image"

say ""
say "Build report (anything the base could not provide):"
docker run --rm --entrypoint cat "$BUILD_IMAGE" /usr/local/share/openplay/render-packages.txt 2>/dev/null \
  || say "(no report: the image predates install-render-packages.sh)"

step "2. doctor.sh"
if [ -f "$ENV_FILE" ]; then
  ./doctor.sh "$ENV_FILE"
else
  say "$ENV_FILE not found; running ./doctor.sh with its defaults"
  ./doctor.sh
fi
say "doctor.sh exit code: $?"

step "3. Test session"
$COMPOSE up -d control-plane || { say "ERROR: control plane did not start"; exit 4; }

say "Waiting for $CONTROL_URL/api/health ..."
code="000"
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "$CONTROL_URL/api/health" 2>/dev/null || echo 000)"
  [ "$code" = "200" ] && break
  sleep 1
done
say "health status: $code"
if [ "$code" != "200" ]; then
  say "Control plane is not answering; its log follows."
  docker logs --tail 200 openplay-control-plane 2>&1 || true
  exit 5
fi
curl -s "$CONTROL_URL/api/health"; echo

say ""
say "Starting a session (profile wifi) ..."
RESP="$(curl -s -X POST "$CONTROL_URL/api/session/start" \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"profile":"wifi"}')"
say "response: $RESP"

WORKER="$(printf '%s' "$RESP" | sed -n 's/.*"container"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
if [ -z "$WORKER" ]; then
  for _ in $(seq 1 20); do
    WORKER="$(docker ps --format '{{.Names}}' | grep -E '^openplay-' | grep -vE 'control-plane|caddy|coturn' | head -1)"
    [ -n "$WORKER" ] && break
    sleep 1
  done
fi

if [ -z "$WORKER" ]; then
  say "No worker container appeared: the session did not start. Control-plane log:"
  docker logs --tail 200 openplay-control-plane 2>&1 || true
  exit 6
fi

say "worker container: $WORKER"
say "Waiting 60s for the desktop and the Steam launcher to settle ..."
for i in $(seq 1 12); do
  sleep 5
  printf '  %ss\n' "$((i * 5))"
done

say ""
say "--- worker status ---"
docker ps --filter "name=$WORKER" --format '{{.Names}}  {{.Status}}  {{.Ports}}' 2>&1 || true

say ""
say "--- steam process ---"
docker exec "$WORKER" sh -c 'pgrep -x steam >/dev/null 2>&1 || pgrep -x steamwebhelper >/dev/null 2>&1 && echo running || echo "not running"' 2>&1 || true

say ""
say "--- /tmp/openplay-steam.log (launcher) ---"
docker exec "$WORKER" sh -c 'cat /tmp/openplay-steam.log 2>/dev/null || echo "(no launcher log)"' 2>&1 || say "could not read the launcher log"

say ""
say "--- docker logs $WORKER (tail 300) ---"
docker logs --tail 300 "$WORKER" 2>&1 || true

say ""
say "--- docker logs openplay-control-plane (tail 100) ---"
docker logs --tail 100 openplay-control-plane 2>&1 || true

say ""
say "--- doctor.sh with the live worker (section 8 onwards) ---"
if [ -f "$ENV_FILE" ]; then
  ./doctor.sh "$ENV_FILE" 2>&1 | sed -n '/8\. Live session/,$p'
else
  ./doctor.sh 2>&1 | sed -n '/8\. Live session/,$p'
fi

say ""
say "The session is left running so you can open the stream in a browser."
say "Stop it with:"
say "  curl -s -X POST $CONTROL_URL/api/session/stop -H 'Authorization: Bearer $TOKEN'"
say ""
say "Paste back the file first-session-$STAMP.log (or its launcher and docker-log sections)."
