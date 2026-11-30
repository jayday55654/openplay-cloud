#!/usr/bin/env bash
# OpenPlay Cloud doctor — one command for the GPU box.
#
# Checks everything a real session needs (GPU, NVIDIA runtime, X server
# conflicts, worker image, configuration, GPU pinning, control plane) and, when a
# worker is running, explains why the stream may be black.
#
# Usage:
#   ./doctor.sh              # uses ./.env
#   ./doctor.sh /path/.env   # explicit settings file
#   ./doctor.sh --fix        # apply the safe .env fixes, then restart the control plane
#   ./doctor.sh --help
#
# Exit code: 1 if anything FAILed, 0 otherwise.
#
# Overridable for testing: ENV_FILE, DOCKER_BIN, NVIDIA_SMI_BIN, CONTROL_PORT.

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

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKER_BIN="${DOCKER_BIN:-docker}"
NVIDIA_SMI_BIN="${NVIDIA_SMI_BIN:-nvidia-smi}"
CONTROL_PORT="${CONTROL_PORT:-8000}"
FIX=0
ENV_FILE=""
for arg in "$@"; do
  case "$arg" in
    --fix) FIX=1 ;;
    --help|-h) FIX=0 ;;
    -*) ;;
    *) [ -z "$ENV_FILE" ] && ENV_FILE="$arg" ;;
  esac
done
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env}"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
CONSUMER_GPU=0
GPU_COUNT=0
GPU_OK=0
GPU_UUIDS=""
DOCKER_OK=0
IMAGE_OK=0
SHM_BAD=0
FIXED_ANY=0
RANDR_BAD=0
RANDR_FREE=""
PASSTHRU_BAD=0
CP_GPU_BAD=0
IMAGE_BAD=0
IP_BAD=0
DRM_OK=0
DRM_NODES=""
GPU_MODE=""
PIN_SKIP=0
IMAGE_TO_CHECK=""
IMAGE_BUILD_CMD=""

if [ -t 1 ]; then
  C_PASS=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_PASS=""; C_WARN=""; C_FAIL=""; C_DIM=""; C_OFF=""
fi

pass() { printf '%s[PASS]%s %s\n' "$C_PASS" "$C_OFF" "$1"; PASS_COUNT=$((PASS_COUNT + 1)); }
warn() { printf '%s[WARN]%s %s\n' "$C_WARN" "$C_OFF" "$1"; WARN_COUNT=$((WARN_COUNT + 1)); }
fail() { printf '%s[FAIL]%s %s\n' "$C_FAIL" "$C_OFF" "$1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
info() { printf '%s       %s%s\n' "$C_DIM" "$1" "$C_OFF"; }
section() { printf '\n-- %s --\n' "$1"; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
  exit 0
fi

set_env() { # $1=key $2=value, edited in place
  local key="$1" value="$2" tmp
  if [ ! -f "$ENV_FILE" ]; then
    [ -f "$SCRIPT_DIR/.env.example" ] && cp "$SCRIPT_DIR/.env.example" "$ENV_FILE" || : >"$ENV_FILE"
  fi
  tmp="$(mktemp)"
  if grep -qE "^[#[:space:]]*${key}=" "$ENV_FILE"; then
    sed "s|^[#[:space:]]*${key}=.*|${key}=${value}|" "$ENV_FILE" >"$tmp"
  else
    cp "$ENV_FILE" "$tmp"
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
  fi
  mv "$tmp" "$ENV_FILE"
}

fix_set() { # $1=key $2=value, only when different
  local current
  current="$(env_get "$1")"
  [ "$current" = "$2" ] && return 0
  set_env "$1" "$2"
  info "fixed: $1=$2 (was ${current:-unset})"
  FIXED_ANY=1
}

detected_ip() {
  ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1
}

restart_control_plane() {
  if command -v "$DOCKER_BIN" >/dev/null 2>&1 && "$DOCKER_BIN" info >/dev/null 2>&1; then
    if "$DOCKER_BIN" compose version >/dev/null 2>&1; then
      ( cd "$SCRIPT_DIR" && "$DOCKER_BIN" compose up -d --force-recreate control-plane )
    elif command -v docker-compose >/dev/null 2>&1; then
      ( cd "$SCRIPT_DIR" && docker-compose up -d --force-recreate control-plane )
    else
      info "restart it yourself: docker compose up -d --force-recreate control-plane"
      return 1
    fi
  else
    info "Docker is not reachable here; start the control plane yourself after copying .env"
    return 1
  fi
}

# --- settings ---------------------------------------------------------------
env_get() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$ENV_FILE" 2>/dev/null |
    tail -1 | sed 's/[[:space:]]*#.*$//' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -d '"'
}

setting() {
  local value
  value="$(env_get "$1")"
  if [ -n "$value" ]; then printf '%s' "$value"; else printf '%s' "$2"; fi
}

echo "=== OpenPlay Cloud doctor ==="
if [ -f "$ENV_FILE" ]; then
  pass "reading settings from $ENV_FILE"
else
  warn "no $ENV_FILE found, using defaults (copy .env.example to .env)"
fi

PUBLIC_HOST_IP="$(setting PUBLIC_HOST_IP 127.0.0.1)"
WORKER_IMAGE="$(setting CLOUD_WORKER_IMAGE openplay/worker:latest)"
WORKER_RUNTIME="$(setting WORKER_RUNTIME nvidia)"
WORKER_GPUS="$(setting WORKER_GPUS 1)"
WORKER_SHM="$(setting WORKER_SHM 2g)"
WORKER_VIDEO_PORT="$(setting WORKER_VIDEO_PORT DFP)"
WORKER_GPU_MODE="$(setting WORKER_GPU_MODE auto | tr 'A-Z' 'a-z')"
WORKER_IMAGE_EGL="$(setting CLOUD_WORKER_IMAGE_EGL openplay/worker-egl:latest)"
DRM_DEVICE_DIR="$(setting DRM_DEVICE_DIR /dev/dri)"
DRM_SYSFS="$(setting DRM_SYSFS /sys/class/drm)"
WORKER_GPU_IDS="$(setting WORKER_GPU_IDS "")"
WORKER_TLS="$(setting WORKER_TLS false | tr 'A-Z' 'a-z')"
WORKER_CERT_DIR="$(setting WORKER_CERT_DIR "")"
SELKIES_MODE="$(setting SELKIES_MODE websockets)"
MAX_SESSIONS="$(setting MAX_SESSIONS 8)"
TURN_URL="$(setting TURN_URL "")"
STREAM_WIDTH="$(setting STREAM_WIDTH 1920)"
STREAM_HEIGHT="$(setting STREAM_HEIGHT 1080)"
STREAM_FPS="$(setting STREAM_FPS 60)"
DISPLAY_NUM="$(setting DISPLAY_NUM "")"

# --- 1. Acceleration: NVIDIA, Mesa (/dev/dri) or software -------------------
section "1. Acceleration (NVIDIA GPU, /dev/dri, software)"

DRM_NODES=""
if [ -d "$DRM_DEVICE_DIR" ]; then
  DRM_NODES="$(ls "$DRM_DEVICE_DIR" 2>/dev/null | grep -E '^(renderD|card)[0-9]+$' |
    sed "s|^|$DRM_DEVICE_DIR/|" | sort)"
fi
if [ -n "$DRM_NODES" ]; then DRM_OK=1; fi

GPU_TABLE=""
if command -v "$NVIDIA_SMI_BIN" >/dev/null 2>&1; then
  GPU_TABLE="$("$NVIDIA_SMI_BIN" --query-gpu=index,name,driver_version,display_active --format=csv,noheader 2>/dev/null)"
fi

case "$WORKER_GPU_MODE" in
  nvidia|drm|software) GPU_MODE="$WORKER_GPU_MODE" ;;
  *)
    if [ -n "$GPU_TABLE" ] && [ "${WORKER_GPUS:-1}" -gt 0 ] 2>/dev/null; then
      GPU_MODE=nvidia
    elif [ "$DRM_OK" = "1" ]; then
      GPU_MODE=drm
    else
      GPU_MODE=software
    fi
    ;;
esac
info "acceleration for new sessions: $GPU_MODE (WORKER_GPU_MODE=$WORKER_GPU_MODE)"

if [ "$GPU_MODE" = "nvidia" ]; then
  if ! command -v "$NVIDIA_SMI_BIN" >/dev/null 2>&1; then
    fail "WORKER_GPU_MODE=nvidia, but nvidia-smi is not installed"
    info "Install the normal (not headless) driver, or set WORKER_GPU_MODE=auto."
  elif [ -z "$GPU_TABLE" ]; then
    fail "nvidia-smi ran, but no GPU responded (kernel module or PCIe passthrough)"
    info "Check: lsmod | grep nvidia    and whether the GPU is passed into this host."
    info "With WORKER_GPU_MODE=auto this host would fall back to /dev/dri or software."
  else
    GPU_OK=1
    GPU_COUNT="$(printf '%s\n' "$GPU_TABLE" | grep -c .)"
    # The UUID list is what pinning uses, so it decides the count when available.
    GPU_UUIDS="$("$NVIDIA_SMI_BIN" --query-gpu=uuid --format=csv,noheader 2>/dev/null | sed '/^$/d')"
    UUID_COUNT="$(printf '%s\n' "$GPU_UUIDS" | grep -c . 2>/dev/null)"
    UUID_COUNT="${UUID_COUNT:-0}"
    if [ "$UUID_COUNT" -gt 0 ]; then GPU_COUNT="$UUID_COUNT"; fi
    pass "$GPU_COUNT NVIDIA GPU(s) visible"
    while IFS= read -r line; do info "$line"; done <<<"$GPU_TABLE"

    if printf '%s' "$GPU_TABLE" | grep -qi 'Enabled'; then
      warn "a GPU reports display_active=Enabled: a host display is using it"
      info "The worker's X server needs exclusive use of its GPU."
    fi
    if printf '%s' "$GPU_TABLE" | grep -qiE 'geforce|rtx|gtx|radeon|arc a'; then
      CONSUMER_GPU=1
      info "consumer GPU: WORKER_VIDEO_PORT usually needs an empty DP-* port, not DFP"
    fi
  fi
fi

if [ "$GPU_MODE" = "drm" ]; then
  if [ "$DRM_OK" = "1" ]; then
    pass "Mesa GPU via $DRM_DEVICE_DIR: $(printf '%s' "$DRM_NODES" | tr '\n' ' ')"
    DRM_NODE="$(printf '%s\n' "$DRM_NODES" | grep -m1 'renderD' || printf '%s\n' "$DRM_NODES" | head -1)"
    DRM_UEVENT="$DRM_SYSFS/$(basename "$DRM_NODE")/device/uevent"
    if [ -r "$DRM_UEVENT" ] && grep -qiE 'virtio|virgl|venus' "$DRM_UEVENT"; then
      info "virtio GPU (VM guest): Mesa uses VirGL for OpenGL and Venus for Vulkan"
    else
      info "native Mesa GPU (Intel, AMD or Adreno); the EGL image shares it"
    fi
    if command -v vainfo >/dev/null 2>&1; then
      if vainfo 2>/dev/null | grep -qE 'VAProfileH264.*VAEntrypointEnc'; then
        info "the host has VA-API H.264 encode; the worker also encodes H.264 in software (libx264 in pixelflux)"
      else
        info "no VA-API H.264 encode entrypoint: the worker encodes H.264 with libx264 on the CPU"
      fi
    else
      info "install vainfo (or run ./gpu_bootstrap.sh) to test VA-API encoding"
    fi
  else
    fail "WORKER_GPU_MODE=drm, but $DRM_DEVICE_DIR has no renderD*/card* node"
    info "Pass the GPU in (--device /dev/dri), or leave WORKER_GPU_MODE=auto."
  fi
elif [ "$GPU_MODE" = "software" ]; then
  warn "no NVIDIA GPU and no node in $DRM_DEVICE_DIR: sessions render on the CPU"
  info "The EGL image draws with LLVMpipe/Lavapipe and encodes H.264 with libx264 (bundled in pixelflux)."
  info "Steam's interface works; games will be slow. Plug in a GPU to change that."
fi

if [ "$GPU_MODE" = "nvidia" ] && command -v ldconfig >/dev/null 2>&1; then
  if ldconfig -p 2>/dev/null | grep -q 'libnvidia-glcore'; then
    pass "NVIDIA graphics libraries present"
  else
    warn "libnvidia-glcore not found: a headless driver package has no graphics libraries"
    info "nvidia-headless streams a black screen. Install the regular driver meta-package."
  fi
fi

if [ "$GPU_MODE" = "nvidia" ]; then
  if ! command -v nvidia-ctk >/dev/null 2>&1 && ! command -v nvidia-container-cli >/dev/null 2>&1; then
    warn "NVIDIA Container Toolkit not found (nvidia-ctk / nvidia-container-cli)"
    info "Install it, then: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
  else
    pass "NVIDIA Container Toolkit installed"
  fi
fi

# --- 2. Docker and runtime --------------------------------------------------
section "2. Docker and NVIDIA runtime"

if ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
  fail "docker CLI not found"
else
  if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
    fail "cannot talk to the Docker daemon (not running, or no permission)"
    info "Try: sudo systemctl start docker    or    sudo usermod -aG docker \$USER"
  else
    DOCKER_OK=1
    pass "Docker daemon is running"
    RUNTIMES="$("$DOCKER_BIN" info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null)"
    if [ "$GPU_MODE" != "nvidia" ]; then
      info "runtime '${WORKER_RUNTIME}' is not used in $GPU_MODE mode"
    elif printf '%s' "$RUNTIMES" | grep -qw "${WORKER_RUNTIME:-nvidia}"; then
      pass "runtime '${WORKER_RUNTIME:-nvidia}' is registered"
    else
      fail "Docker has no '${WORKER_RUNTIME:-nvidia}' runtime (registered: ${RUNTIMES:-none})"
      info "sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
    fi
  fi
fi

# --- 3. X server conflicts --------------------------------------------------
section "3. X server conflicts"

if [ -z "$DISPLAY_NUM" ]; then
  info "DISPLAY_NUM is unset: each worker lets its image pick a display (recommended)"
else
  X_LOCK="/tmp/.X${DISPLAY_NUM}-lock"
  X_SOCK="/tmp/.X11-unix/X${DISPLAY_NUM}"
  if [ -e "$X_LOCK" ] || [ -e "$X_SOCK" ]; then
    if pgrep -af "X.*:${DISPLAY_NUM}" >/dev/null 2>&1; then
      warn "display :${DISPLAY_NUM} is already in use by an active X process"
      pgrep -af "X.*:${DISPLAY_NUM}" | while IFS= read -r line; do info "$line"; done
    else
      warn "stale lock/socket for :${DISPLAY_NUM} without a running X process"
      info "Remove $X_LOCK / $X_SOCK if the worker fails to start."
    fi
  else
    pass "no conflicting X lock or socket on :${DISPLAY_NUM}"
  fi
fi

HOST_X="$(pgrep -a Xorg 2>/dev/null | grep -vE 'docker|containerd' || true)"
if [ -n "$HOST_X" ]; then
  warn "a host X server is running and may own a GPU"
  printf '%s\n' "$HOST_X" | while IFS= read -r line; do info "$line"; done
  info "Stop the desktop on that GPU, or reserve a different GPU for workers."
else
  pass "no host Xorg running"
fi

if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet display-manager 2>/dev/null; then
  warn "a display manager is active (it starts an X server on the GPU)"
  info "Disable it for the worker GPU: sudo systemctl disable --now gdm3|lightdm|sddm"
fi

# --- 4. Worker image and GPU passthrough ------------------------------------
section "4. Worker image and GPU passthrough"

IMAGE_TO_CHECK="$WORKER_IMAGE"
IMAGE_BUILD_CMD="docker build -f Dockerfile.worker -t $WORKER_IMAGE ."
if [ "$GPU_MODE" != "nvidia" ]; then
  # drm and software sessions run on the EGL image, which ships Xvfb.
  IMAGE_TO_CHECK="$WORKER_IMAGE_EGL"
  IMAGE_BUILD_CMD="docker build -f Dockerfile.worker --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 -t $WORKER_IMAGE_EGL ."
fi

if [ "$DOCKER_OK" != "1" ]; then
  info "skipped (Docker not reachable)"
elif "$DOCKER_BIN" image inspect "$IMAGE_TO_CHECK" >/dev/null 2>&1; then
  IMAGE_OK=1
  pass "worker image present: $IMAGE_TO_CHECK"
  if [ "$GPU_MODE" = "nvidia" ]; then
    # --entrypoint: the image's own entrypoint would swallow this command.
    CONTAINER_GPU="$("$DOCKER_BIN" run --rm --gpus "${WORKER_GPUS}" --runtime "$WORKER_RUNTIME" \
      --entrypoint nvidia-smi "$IMAGE_TO_CHECK" -L 2>&1)"
    if printf '%s' "$CONTAINER_GPU" | grep -q 'GPU 0'; then
      pass "GPU visible inside the worker image"
    else
      fail "GPU not visible inside a container"
      info "$(printf '%s' "$CONTAINER_GPU" | tail -2 | tr '\n' ' ')"
      info "Check the toolkit install and that WORKER_RUNTIME matches a registered runtime."
    fi
  elif IMAGE_REPORT="$("$DOCKER_BIN" run --rm --entrypoint cat "$IMAGE_TO_CHECK" \
      /usr/local/share/openplay/render-packages.txt 2>/dev/null)" && [ -n "$IMAGE_REPORT" ]; then
    # The build records what it could not install instead of failing.
    if printf '%s' "$IMAGE_REPORT" | grep -qx 'lavapipe_icd=yes'; then
      pass "software renderers in the image: Lavapipe plus Mesa for the CPU path"
    else
      warn "the image has no Lavapipe Vulkan ICD: the CPU path cannot render Vulkan"
      info "Fix: $IMAGE_BUILD_CMD"
    fi
    MISSING_RENDER="$(printf '%s\n' "$IMAGE_REPORT" | sed -n 's/^missing=//p' | head -1)"
    if [ -n "$MISSING_RENDER" ]; then
      warn "the image was built without: $MISSING_RENDER"
      info "The build kept going on purpose; 32-bit Steam/DXVK or the CPU path is limited."
      info "Install them inside the image, or rebuild on a base that ships them."
    else
      pass "no render package was missing when the image was built"
    fi
  elif "$DOCKER_BIN" run --rm --entrypoint sh "$IMAGE_TO_CHECK" -c \
      'test -f /usr/share/vulkan/icd.d/lvp_icd.x86_64.json && ls /usr/lib/i386-linux-gnu/dri/ >/dev/null 2>&1' \
      >/dev/null 2>&1; then
    pass "software renderers in the image: Lavapipe plus 32-bit Mesa for Steam/DXVK"
  else
    warn "the image has no Lavapipe ICD or no 32-bit Mesa: the CPU path cannot render"
    info "Fix: $IMAGE_BUILD_CMD"
  fi
else
  fail "worker image '$IMAGE_TO_CHECK' is not built"
  info "Fix: $IMAGE_BUILD_CMD"
  IMAGE_BAD=1
fi

# --- 5. Configuration -------------------------------------------------------
section "5. Configuration"

case "$PUBLIC_HOST_IP" in
  "")
    warn "PUBLIC_HOST_IP is empty: auto-detected on the host, wrong inside Docker"
    info "Leave it empty only when the control plane runs on the host."
    info "In Docker set it to the LAN IP your phone uses (capture-first-session.sh fills it)."
    IP_BAD=1
    ;;
  127.0.0.1|localhost)
    warn "PUBLIC_HOST_IP=$PUBLIC_HOST_IP: only this machine can reach that address"
    info "Set it to the LAN or public IP your phone uses (e.g. 192.168.1.20)."
    IP_BAD=1
    ;;
  *) pass "PUBLIC_HOST_IP=$PUBLIC_HOST_IP" ;;
esac

if [ "$GPU_MODE" = "nvidia" ] && [ "$GPU_COUNT" -gt 0 ] && [ "$MAX_SESSIONS" -gt "$GPU_COUNT" ] 2>/dev/null; then
  warn "MAX_SESSIONS=$MAX_SESSIONS but only $GPU_COUNT GPU(s): the extra sessions are refused"
  info "Set MAX_SESSIONS=$GPU_COUNT for exactly one stream per card, or build on"
  info "selkies-egl-desktop to share a GPU between containers."
else
  pass "MAX_SESSIONS=$MAX_SESSIONS"
fi

if [ "$GPU_MODE" != "nvidia" ]; then
  info "WORKER_GPUS=$WORKER_GPUS is not used in $GPU_MODE mode"
elif [ "$GPU_COUNT" -gt 0 ] && [ "$WORKER_GPUS" -gt "$GPU_COUNT" ] 2>/dev/null; then
  fail "WORKER_GPUS=$WORKER_GPUS is more than the $GPU_COUNT GPU(s) present"
else
  pass "WORKER_GPUS=$WORKER_GPUS"
fi

case "$WORKER_SHM" in
  2g|2G|3g|3G|[4-9]g|[0-9][0-9]*g) pass "WORKER_SHM=$WORKER_SHM" ;;
  *) warn "WORKER_SHM=$WORKER_SHM is below the documented 2g: the desktop crashes and the stream stays black"
     info "Set WORKER_SHM=2g."
     SHM_BAD=1 ;;
esac

if [ "$GPU_MODE" != "nvidia" ]; then
  info "WORKER_VIDEO_PORT=$WORKER_VIDEO_PORT is not used in $GPU_MODE mode"
elif [ "$CONSUMER_GPU" = "1" ] && [ "$WORKER_VIDEO_PORT" = "DFP" ]; then
  warn "consumer GPU with WORKER_VIDEO_PORT=DFP: the driver may report no output, so nothing is captured"
  info "List ports inside the session (xrandr -q) and set WORKER_VIDEO_PORT to an empty DP-*."
  info "Datacenter/Tesla cards keep DFP."
else
  pass "WORKER_VIDEO_PORT=$WORKER_VIDEO_PORT"
fi

case "$WORKER_TLS" in
  1|true|yes|on)
    if [ -n "$WORKER_CERT_DIR" ] && [ -d "$WORKER_CERT_DIR" ]; then
      pass "WORKER_TLS with certificates in $WORKER_CERT_DIR"
    else
      warn "WORKER_TLS=true without WORKER_CERT_DIR: the self-signed certificate is used"
      info "Browsers warn on it and inline embedding from an HTTPS page fails."
    fi
    ;;
  *) pass "WORKER_TLS=$WORKER_TLS (plain HTTP on the LAN)" ;;
esac

if ! printf '%s' "$STREAM_WIDTH" | grep -qE '^[0-9]+$' || ! printf '%s' "$STREAM_HEIGHT" | grep -qE '^[0-9]+$'; then
  fail "STREAM_WIDTH/STREAM_HEIGHT must be numbers (got ${STREAM_WIDTH}x${STREAM_HEIGHT})"
elif [ $((STREAM_WIDTH % 2)) -ne 0 ] || [ $((STREAM_HEIGHT % 2)) -ne 0 ]; then
  warn "stream resolution ${STREAM_WIDTH}x${STREAM_HEIGHT}: odd dimensions are rejected by H.264 encoders"
else
  pass "stream resolution ${STREAM_WIDTH}x${STREAM_HEIGHT} (initial mode; the player may resize)"
fi

if ! printf '%s' "$STREAM_FPS" | grep -qE '^[0-9]+$'; then
  fail "STREAM_FPS must be a number (got $STREAM_FPS)"
elif [ "$STREAM_FPS" -lt 24 ] || [ "$STREAM_FPS" -gt 120 ]; then
  warn "STREAM_FPS=$STREAM_FPS is outside the sensible 24-120 range"
else
  pass "STREAM_FPS=$STREAM_FPS (Wi-Fi starts at 60, mobile data at 30)"
fi

if [ "$SELKIES_MODE" = "webrtc" ] && [ -z "$TURN_URL" ]; then
  warn "SELKIES_MODE=webrtc without TURN_URL: players behind carrier NAT/CGNAT cannot connect"
  info "Use SELKIES_MODE=websockets (no TURN needed) or run coturn with a TURN_URL."
else
  pass "transport=$SELKIES_MODE${TURN_URL:+ (TURN: $TURN_URL)}"
fi

# --- 6. Control plane -------------------------------------------------------
section "6. Control plane"

if command -v curl >/dev/null 2>&1; then
  HEALTH="$(curl -sf --max-time 3 "http://127.0.0.1:${CONTROL_PORT}/api/health" 2>/dev/null)"
  if [ -z "$HEALTH" ]; then
    warn "no control plane on http://127.0.0.1:${CONTROL_PORT}/api/health"
    info "Start it: uvicorn main:app --host 0.0.0.0 --port ${CONTROL_PORT}"
  elif printf '%s' "$HEALTH" | grep -q '"docker": *false'; then
    fail "the control plane on :${CONTROL_PORT} cannot reach Docker (its own view)"
    info "If Docker is healthy above, the control plane runs somewhere without the socket:"
    info "mount /var/run/docker.sock into it, or start it on this host."
  else
    pass "control plane healthy on port ${CONTROL_PORT}"
    FREE="$(printf '%s' "$HEALTH" | grep -oE '"free_gpus": *[0-9]+' | grep -oE '[0-9]+' | head -1)"
    ACTIVE="$(printf '%s' "$HEALTH" | grep -oE '"active_sessions": *[0-9]+' | grep -oE '[0-9]+' | head -1)"
    SOURCE="$(printf '%s' "$HEALTH" | grep -oE '"gpu_source": *"[a-zA-Z_-]+"' | sed 's/.*"\([a-zA-Z_-]*\)"$/\1/' | head -1)"
    [ -n "${FREE:-}" ] && info "free GPUs reported: $FREE (source: ${SOURCE:-unknown})"
    if [ "$GPU_MODE" = "nvidia" ] && [ "${WORKER_GPUS:-1}" -gt 0 ] 2>/dev/null && [ "${FREE:-1}" -eq 0 ] && [ "${ACTIVE:-0}" -eq 0 ]; then
      fail "the control plane sees 0 free GPUs and no sessions: it cannot pin anything"
      info "A control plane in Docker needs the GPU UUIDs. On the host, run:"
      info "  WORKER_GPU_IDS=$("$NVIDIA_SMI_BIN" --query-gpu=uuid --format=csv,noheader 2>/dev/null | paste -sd, -)"
      info "and put that line in .env, then restart the control plane."
      CP_GPU_BAD=1
    fi
  fi
else
  warn "curl not found, skipped the control plane check"
fi

# --- 7. GPU pinning ---------------------------------------------------------
section "7. GPU pinning (one session per card)"

if [ "$GPU_MODE" != "nvidia" ]; then
  PIN_SKIP=1
  info "$GPU_MODE mode: sessions share one device instead of pinning a card"
  info "MAX_SESSIONS=$MAX_SESSIONS is what limits how many run at once"
fi

if [ -z "${GPU_UUIDS:-}" ] && [ "$GPU_OK" = "1" ]; then
  GPU_UUIDS="$("$NVIDIA_SMI_BIN" --query-gpu=uuid --format=csv,noheader 2>/dev/null | sed '/^$/d')"
fi

if [ "$PIN_SKIP" = "1" ]; then
  :
elif [ -n "$WORKER_GPU_IDS" ]; then
  PINNABLE="$(printf '%s' "$WORKER_GPU_IDS" | tr ',' '\n' | sed '/^$/d')"
  pass "WORKER_GPU_IDS pins to: $(printf '%s' "$PINNABLE" | tr '\n' ' ')"
elif [ -n "$GPU_UUIDS" ]; then
  PINNABLE="$GPU_UUIDS"
  pass "control plane can pin $(printf '%s\n' "$PINNABLE" | grep -c .) GPU(s) by UUID"
else
  fail "no GPU UUIDs available: the control plane cannot pin sessions"
  info "Fix nvidia-smi, or set WORKER_GPU_IDS (required when the control plane runs in a container)."
fi

PINNABLE_COUNT="$(printf '%s\n' "${PINNABLE:-}" | grep -c . 2>/dev/null)"
PINNABLE_COUNT="${PINNABLE_COUNT:-0}"
if [ "$PINNABLE_COUNT" -gt 0 ] && [ "$MAX_SESSIONS" -gt "$PINNABLE_COUNT" ] 2>/dev/null; then
  warn "MAX_SESSIONS=$MAX_SESSIONS but only $PINNABLE_COUNT pinnable GPU(s): extra sessions will be refused"
fi

if [ "$DOCKER_OK" != "1" ]; then
  info "live containers not inspected (Docker unavailable)"
elif [ "$PIN_SKIP" = "1" ]; then
  :
else
  # Workers carry the openplay.session label; the openplay-<12 hex> name shape is
  # the fallback. A name filter would also return openplay-control-plane here.
  CONTAINERS="$("$DOCKER_BIN" ps --filter label=openplay.session --format '{{.Names}}' 2>/dev/null | sed '/^$/d')"
  [ -n "$CONTAINERS" ] || CONTAINERS="$("$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null | sed '/^$/d' || true)"
  # Keep session containers only: openplay-<12 hex>. That drops the control plane.
  CONTAINERS="$(printf '%s\n' "$CONTAINERS" | grep -E '^openplay-[0-9a-f]{12}$' || true)"
  if [ -z "$CONTAINERS" ]; then
    info "no running worker (start one, then re-run to check pinning and diagnose a black stream)"
  else
    CLAIMED=""
    for container in $CONTAINERS; do
      REQ="$("$DOCKER_BIN" inspect -f '{{json .HostConfig.DeviceRequests}}' "$container" 2>/dev/null || echo "")"
      IDS="$(printf '%s' "$REQ" | grep -oE 'GPU-[A-Za-z0-9-]+' | sort -u | tr '\n' ' ')"
      if [ -z "$IDS" ]; then
        if printf '%s' "$REQ" | grep -q '"Count":[1-9]'; then
          fail "$container asks for a GPU without pinning a device id (it could share a card)"
          info "Stop it, restart the control plane, relaunch."
        else
          warn "$container has no GPU device request at all"
        fi
      else
        pass "$container is pinned to $IDS"
        for id in $IDS; do
          if printf '%s' "$CLAIMED" | grep -qw "$id"; then
            fail "GPU $id is claimed by more than one running worker"
          fi
          CLAIMED="$CLAIMED $id"
        done
      fi
    done
  fi
fi

# --- 8. Live session: why is the stream black? ------------------------------
# The header is deliberately plain and always printed, so this works whatever
# else changed:
#   ./doctor.sh | sed -n '/Live session/,$p'
section "8. Live session"
info "why the stream is black, when a session is running"

# The control plane is named openplay-control-plane and sorts before every
# openplay-<session> worker, so `--filter name=openplay- | head -1` picked the
# control plane and then blamed the session for everything the control plane
# answered: no Steam process, no GPU node, no desktop. Match the worker label,
# and fall back to the openplay-<12 hex> name shape.
CONTAINER=""
if [ "$DOCKER_OK" = "1" ]; then
  CONTAINER="$("$DOCKER_BIN" ps --filter label=openplay.session --format '{{.Names}}' 2>/dev/null | head -1)"
  [ -n "$CONTAINER" ] || CONTAINER="$("$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null \
    | grep -E '^openplay-[0-9a-f]{12}$' | head -1 || true)"
  # A session container is always openplay-<12 hex chars>; anything else that
  # starts with openplay- (the control plane) is not a session to diagnose.
  printf '%s' "$CONTAINER" | grep -qE '^openplay-[0-9a-f]{12}$' || CONTAINER=""
fi

if [ -z "$CONTAINER" ]; then
  info "no running worker container"
  info "Start one with Open Now, then re-run this script to diagnose a black stream."
else
  pass "worker container: $CONTAINER"
  info "$("$DOCKER_BIN" ps --filter "name=$CONTAINER" --format '{{.Names}}  {{.Status}}  {{.Ports}}' 2>/dev/null)"

  # The codec this session was told to use, and the encoders the image really
  # carries. Video is encoded by pixelflux, not by GStreamer plugins, so the
  # plugin directory says nothing about H.264 - this is the answer.
  ENCODER_LINE="$("$DOCKER_BIN" inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" 2>/dev/null | grep '^SELKIES_ENCODER=' | head -1 || true)"
  if [ -n "$ENCODER_LINE" ]; then
    pass "encoder menu: ${ENCODER_LINE#SELKIES_ENCODER=}"
  else
    info "no SELKIES_ENCODER set: the image's own menu applies"
  fi
  SOFTWARE_ENCODERS="$("$DOCKER_BIN" exec "$CONTAINER" python3 -c 'import pixelflux; print(pixelflux.SOFTWARE_ENCODERS)' 2>/dev/null | head -1 || true)"
  if [ -n "$SOFTWARE_ENCODERS" ]; then
    info "software encoders in the image: $SOFTWARE_ENCODERS"
  fi

  if [ "$GPU_MODE" = "software" ]; then
    info "CPU session: no GPU device is expected inside $CONTAINER"
  elif [ "$GPU_MODE" = "drm" ]; then
    if "$DOCKER_BIN" exec "$CONTAINER" sh -c 'ls /dev/dri/renderD* >/dev/null 2>&1' 2>/dev/null; then
      pass "DRM render node visible inside $CONTAINER"
    else
      fail "no /dev/dri render node inside $CONTAINER: the Mesa GPU was not passed in"
      PASSTHRU_BAD=1
    fi
  elif "$DOCKER_BIN" exec "$CONTAINER" nvidia-smi -L >/dev/null 2>&1; then
    pass "GPU visible inside $CONTAINER"
  else
    fail "GPU is not visible inside $CONTAINER: passthrough failed for this worker"
    PASSTHRU_BAD=1
  fi

  if "$DOCKER_BIN" exec "$CONTAINER" sh -c 'pgrep -x steam >/dev/null 2>&1 || pgrep -x steamwebhelper >/dev/null 2>&1'; then
    pass "Steam process is running"
  elif "$DOCKER_BIN" exec "$CONTAINER" pgrep -f 'session-error\.html' >/dev/null 2>&1; then
    warn "Steam is not running; the fallback screen is showing (stream works, no game UI)"
    info "The launcher log says why:"
    info "  $DOCKER_BIN exec $CONTAINER tail -20 /tmp/openplay-steam.log"
    info "Steam retries a few times before giving up; if it repeats, check the image and disk space."
  else
    fail "Steam is not running and no fallback screen is up"
    info "The autostart entry needs Plasma (START_PLASMA must not be false). Test manually:"
    info "  $DOCKER_BIN exec $CONTAINER sh -c 'steam -gamepadui ${LAUNCH_URI:-steam://open/bigpicture}'"
    info "Launcher log: $DOCKER_BIN exec $CONTAINER tail -20 /tmp/openplay-steam.log"
  fi

  SESSION_FAILS_BEFORE=$FAIL_COUNT
  XR=""
  if [ "$GPU_MODE" != "nvidia" ]; then
    info "$GPU_MODE mode: the base's own display server (Xvfb) draws the desktop"
    info "There is no GPU output to pick, so WORKER_VIDEO_PORT does not apply"
  else
    XR="$("$DOCKER_BIN" exec "$CONTAINER" xrandr -q 2>&1 || true)"
    if printf '%s' "$XR" | grep -q ' connected'; then
      pass "X display has a connected output"
      printf '%s' "$XR" | grep ' connected' | head -3 | while IFS= read -r line; do info "$line"; done
    elif printf '%s' "$XR" | grep -qiE "can't open display|unable to open|no display"; then
      fail "the worker's X server is not reachable: the GPU's display failed to start"
      info "Read its log: $DOCKER_BIN exec $CONTAINER cat /tmp/runtime-ubuntu/Xorg.log"
    else
      fail "no connected RandR output: there is no desktop area to capture"
      info "Set WORKER_VIDEO_PORT to an empty DP-* port (consumer GPU) or DFP (datacenter)."
      RANDR_BAD=1
    fi
  fi
  FREE_LIST="$(printf '%s\n' "$XR" | grep -E '^[A-Za-z0-9._-]+ disconnected' | awk '{print $1}')"
  if [ -n "$WORKER_VIDEO_PORT" ]; then
    FREE_LIST="$(printf '%s\n' "$FREE_LIST" | grep -vx "$WORKER_VIDEO_PORT" || true)"
  fi
  RANDR_FREE="$(printf '%s\n' "$FREE_LIST" | sed '/^$/d' | head -1)"
  if [ -n "$XR" ] && [ "$WORKER_VIDEO_PORT" != "none" ]; then
    case "$WORKER_VIDEO_PORT" in
      DFP) WANT_PORT='^DFP' ;;
      *) WANT_PORT="^${WORKER_VIDEO_PORT} " ;;
    esac
    if ! printf '%s\n' "$XR" | grep -qE "$WANT_PORT"; then
      warn "WORKER_VIDEO_PORT=$WORKER_VIDEO_PORT matches no output this X server reports"
      RANDR_BAD=1
    fi
  fi
  OUTPUTS="$(printf '%s\n' "$XR" | grep -E '^[A-Za-z0-9._-]+ (connected|disconnected)' | head -8)"
  if [ -n "$OUTPUTS" ]; then
    info "outputs this X server knows (choose an empty one for WORKER_VIDEO_PORT):"
    printf '%s\n' "$OUTPUTS" | while IFS= read -r line; do info "$line"; done
  fi

  LOGS="$("$DOCKER_BIN" logs --tail 200 "$CONTAINER" 2>&1 || true)"
  if printf '%s' "$LOGS" | grep -qi 'framebuffer'; then
    fail "worker reports a framebuffer fallback: its X server could not own the GPU"
    info "A host X server or desktop is using that GPU. Stop it, or give workers another GPU."
  fi
  if printf '%s' "$LOGS" | grep -qiE 'nvenc.*(fail|unavailable)|encoder.*(fail|error)'; then
    warn "encoder errors in the log: try JPEG in the Selkies client to confirm NVENC is the problem"
  fi
  if printf '%s' "$LOGS" | grep -qiE 'out of memory|killed'; then
    warn "OOM messages in the log: check WORKER_SHM (2g) and GPU memory"
  fi

  XORG_ERRS="$("$DOCKER_BIN" exec "$CONTAINER" sh -c 'tail -60 /tmp/runtime-ubuntu/Xorg.log 2>/dev/null' 2>/dev/null |
    grep -iE '\(EE\)|fatal|failed' | head -4)"
  if [ -n "$XORG_ERRS" ]; then
    warn "X server log errors:"
    printf '%s\n' "$XORG_ERRS" | while IFS= read -r line; do info "$line"; done
  fi

  # No -e DISPLAY here: the container's own DISPLAY is the one that exists.
  if "$DOCKER_BIN" exec "$CONTAINER" sh -c 'command -v xwd >/dev/null' 2>/dev/null; then
    SHOT="$("$DOCKER_BIN" exec "$CONTAINER" sh -c 'xwd -root -silent 2>/dev/null | wc -c' 2>/dev/null || echo 0)"
    if [ "${SHOT:-0}" -gt 1000 ] 2>/dev/null; then
      if [ "$FAIL_COUNT" -gt "$SESSION_FAILS_BEFORE" ]; then
        info "capture: ~${SHOT} bytes — the desktop is drawing, so the fault is in capture/encode (see the FAILs above)"
      else
        pass "the desktop is rendering (~${SHOT} bytes captured)"
      fi
    else
      fail "the desktop renders nothing (empty capture): the fault is inside the session"
    fi
  fi
fi

# --- 9. Summary -------------------------------------------------------------
printf '\n=== Summary: %d passed, %d warning(s), %d failed ===\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"

if [ "$((IMAGE_BAD + PASSTHRU_BAD + CP_GPU_BAD + SHM_BAD + RANDR_BAD + IP_BAD))" -gt 0 ]; then
  echo
  echo "Do this next:"
  NEXT=1
  if [ "$IMAGE_BAD" = "1" ]; then
    echo "  $NEXT. Build the worker image: $IMAGE_BUILD_CMD"
    NEXT=$((NEXT + 1))
  fi
  if [ "$PASSTHRU_BAD" = "1" ]; then
    echo "  $NEXT. Install the Container Toolkit, then: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
    NEXT=$((NEXT + 1))
  fi
  if [ "$CP_GPU_BAD" = "1" ]; then
    echo "  $NEXT. Put WORKER_GPU_IDS=<the line printed above> in .env, then: docker compose up -d --force-recreate control-plane"
    NEXT=$((NEXT + 1))
  fi
  if [ "$SHM_BAD" = "1" ]; then
    echo "  $NEXT. Set WORKER_SHM=2g in .env, then: docker compose up -d --force-recreate control-plane"
    NEXT=$((NEXT + 1))
  fi
  if [ "$RANDR_BAD" = "1" ] && [ -n "$RANDR_FREE" ]; then
    echo "  $NEXT. Set WORKER_VIDEO_PORT=$RANDR_FREE in .env, restart the control plane and start a new session"
    NEXT=$((NEXT + 1))
  elif [ "$RANDR_BAD" = "1" ]; then
    echo "  $NEXT. Start a session, then re-run this script so it lists the outputs to choose from"
    NEXT=$((NEXT + 1))
  fi
  if [ "$IP_BAD" = "1" ]; then
    echo "  $NEXT. Set PUBLIC_HOST_IP in .env to the address your phone uses"
    NEXT=$((NEXT + 1))
  fi
fi

if [ "$FIX" = "1" ]; then
  echo
  echo "Applying safe fixes to $ENV_FILE ..."
  if [ "$SHM_BAD" = "1" ]; then fix_set WORKER_SHM 2g; fi
  if [ "$IP_BAD" = "1" ]; then
    NEW_IP="$(detected_ip)"
    if [ -n "$NEW_IP" ] && [ "$NEW_IP" != "127.0.0.1" ]; then
      fix_set PUBLIC_HOST_IP "$NEW_IP"
    else
      info "could not detect a LAN address; set PUBLIC_HOST_IP by hand"
    fi
  fi
  # Only when the running control plane is blind: a hardcoded UUID list would go
  # stale as soon as a GPU is added, and compose can read /proc/driver/nvidia.
  if [ "$CP_GPU_BAD" = "1" ] && [ -z "$(env_get WORKER_GPU_IDS)" ] && [ -n "$GPU_UUIDS" ]; then
    fix_set WORKER_GPU_IDS "$(printf '%s' "$GPU_UUIDS" | paste -sd, -)"
  fi
  if [ "$RANDR_BAD" = "1" ] && [ -n "$RANDR_FREE" ]; then
    fix_set WORKER_VIDEO_PORT "$RANDR_FREE"
  fi
  if [ "$GPU_COUNT" -gt 0 ] 2>/dev/null && [ "$MAX_SESSIONS" -gt "$GPU_COUNT" ] 2>/dev/null; then
    fix_set MAX_SESSIONS "$GPU_COUNT"
  fi

  if [ "$FIXED_ANY" = "1" ]; then
    echo
    echo "Restarting the control plane so it reads the new .env ..."
    if restart_control_plane; then
      info "control plane recreated: start a new session for the worker settings to apply"
    fi
    echo "Re-run ./doctor.sh to confirm."
  else
    echo "Nothing in .env needed changing."
  fi
  if [ "$IMAGE_BAD$PASSTHRU_BAD" != "00" ]; then
    echo "Not automatic: the worker image build and the NVIDIA Container Toolkit."
  fi
fi
if [ "$FAIL_COUNT" -gt 0 ]; then
  echo "Fix the [FAIL] lines above first, then re-run."
  exit 1
fi
if [ "$WARN_COUNT" -gt 0 ]; then
  echo "No blocking problems. Read the [WARN] lines before streaming."
else
  echo "Everything checks out. Start a session and re-run to verify pinning and video."
fi
exit 0
