#!/usr/bin/env bash
# gpu_bootstrap.sh — prepare this host for the GPU it actually has.
#
# Non-destructive: it installs only what is missing, writes one env file, and
# touches nothing else. Run it on the host that runs Docker.
#
#   ./gpu_bootstrap.sh             # check, install what is missing, write the file
#   ./gpu_bootstrap.sh --dry-run   # report only: install nothing, write nothing
#   ./gpu_bootstrap.sh --launch    # ... and start a session through the control plane
#   ./gpu_bootstrap.sh --help
#
# The env file records CARD_TYPE (cpu-lavapipe, virtio-venus, virtio-virgl or
# dri-renderD128), RENDER_MODE and VIDEO_ENCODER.
#
# The three paths the control plane can use:
#   native GPU   Intel, AMD or Adreno through Mesa + VA-API   (WORKER_GPU_MODE=drm)
#   virtio GPU   a VM guest: VirGL for OpenGL, Venus for Vulkan (also drm)
#   no GPU       LLVMpipe + Lavapipe on the CPU, H.264 by x264  (WORKER_GPU_MODE=software)
#
# NVIDIA is not handled here: it needs the driver and the Container Toolkit,
# which ./doctor.sh checks. With an NVIDIA card present that path always wins.
#
# gamescope is deliberately NOT installed. This stack streams a KDE/Selkies
# desktop from a container; nothing on the host launches a compositor, so the
# package would only take up space.
#
# Overridable for testing: RENDER_NODE, DRM_SYSFS, VULKAN_ICD_DIR,
# RENDER_ENV_FILE. No `set -e`: a failed probe must not abort the report.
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

DRY_RUN=0
LAUNCH_SESSION=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --launch) LAUNCH_SESSION=1 ;;
    --help|-h)
      awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      printf 'gpu_bootstrap: unknown option %s (try --help)\n' "$arg" >&2
      exit 2
      ;;
  esac
done

RENDER_ENV_FILE="${RENDER_ENV_FILE:-$HOME/.openplay-render-env}"
CONTROL_URL="${CONTROL_URL:-http://127.0.0.1:${CONTROL_PORT:-8000}}"
TOKEN="${TOKEN:-demo-user-1}"
DRM_SYSFS="${DRM_SYSFS:-/sys/class/drm}"
VULKAN_ICD_DIR="${VULKAN_ICD_DIR:-/usr/share/vulkan/icd.d}"

say() { printf '[gpu_bootstrap] %s\n' "$*"; }
warn() { printf '[gpu_bootstrap] WARNING: %s\n' "$*" >&2; }

as_root() {
  if [ "$(id -u)" = "0" ]; then "$@"; else sudo "$@"; fi
}

find_render_node() {
  local candidate
  if [ -n "${RENDER_NODE:-}" ]; then
    [ -e "$RENDER_NODE" ] && { printf '%s' "$RENDER_NODE"; return 0; }
    return 1
  fi
  for candidate in /dev/dri/renderD* /dev/dri/card*; do
    [ -e "$candidate" ] || continue
    printf '%s' "$candidate"
    return 0
  done
  return 1
}

# virtio-pci is the marker a VM guest exposes; 0x1af4 is its PCI vendor id.
classify_gpu() {
  local node="$1" name uevent vendor
  name="$(basename "$node")"
  uevent="$DRM_SYSFS/$name/device/uevent"
  vendor="$DRM_SYSFS/$name/device/vendor"
  # Venus is a Vulkan driver rather than a PCI name, so this rarely matches;
  # the virtio-pci device and vendor id are what a VM actually exposes.
  if [ -r "$uevent" ] && grep -qi 'venus' "$uevent"; then
    printf 'venus'
    return 0
  fi
  if [ -r "$uevent" ] && grep -qiE 'virtio|virgl' "$uevent"; then
    printf 'virgl'
    return 0
  fi
  if [ -r "$vendor" ] && grep -qi '0x1af4' "$vendor"; then
    printf 'virgl'
    return 0
  fi
  printf 'native'
}

icd_list() { # prints the candidates that exist, colon separated
  local out="" file
  for file in "$@"; do
    [ -f "$file" ] || continue
    out="${out:+$out:}$file"
  done
  printf '%s' "$out"
}

PKGS=""
want_pkg() { dpkg -s "$1" >/dev/null 2>&1 || PKGS="${PKGS:+$PKGS }$1"; }
want_cmd() { command -v "$1" >/dev/null 2>&1 || PKGS="${PKGS:+$PKGS }$2"; }

install_packages() { # $1=packages $2=label
  local pkgs="$1" label="$2"
  [ -n "$pkgs" ] || return 0
  if [ "$DRY_RUN" = "1" ]; then
    say "would install $label: $pkgs"
    return 0
  fi
  say "installing $label: $pkgs"
  # i386 only matters for the 32-bit Steam client; failure is not fatal here.
  as_root dpkg --add-architecture i386 >/dev/null 2>&1 || true
  if ! as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
    warn "apt-get update failed; $pkgs not installed"
    return 1
  fi
  # shellcheck disable=SC2086
  if ! as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    --no-install-recommends $pkgs; then
    warn "could not install $pkgs (the worker image carries its own copies)"
    return 1
  fi
  return 0
}

say "looking for a GPU to stream with ..."
NODE="$(find_render_node || true)"
if [ -n "$NODE" ]; then
  CLASS="$(classify_gpu "$NODE")"
  say "render node: $NODE ($CLASS)"
  case "$CLASS" in
    venus) CARD_TYPE="virtio-venus"; RENDER_MODE="virtio-hw" ;;
    virgl) CARD_TYPE="virtio-virgl"; RENDER_MODE="virtio-hw" ;;
    *)     CARD_TYPE="dri-$(basename "$NODE")"; RENDER_MODE="native-hw" ;;
  esac
else
  CLASS="none"
  CARD_TYPE="cpu-lavapipe"
  RENDER_MODE="software"
  say "no /dev/dri node on this host"
fi

# NVIDIA wins when it is present, exactly as the control plane decides it. The
# DRM probe above cannot see it: an NVIDIA card exposes no /dev/dri node.
GPU_MODE_OVERRIDE="${WORKER_GPU_MODE:-auto}"
HAS_NVIDIA=0
if command -v nvidia-smi >/dev/null 2>&1; then
  if nvidia-smi -L 2>/dev/null | grep -q 'GPU 0'; then
    HAS_NVIDIA=1
  fi
fi
case "$GPU_MODE_OVERRIDE" in
  nvidia|auto|"")
    if [ "$HAS_NVIDIA" = "1" ]; then
      CLASS="nvidia"
      CARD_TYPE="nvidia-gpu"
      RENDER_MODE="nvidia-hw"
      say "NVIDIA GPU detected: nvidia mode (pinned by UUID), encoder nvenc"
    fi
    ;;
esac

# vulkan-tools and vainfo are the probes this script and doctor.sh use. The
# Mesa packages only matter on a host with a GPU; the worker image has its own.
case "$CLASS" in
  venus|virgl|native) want_pkg mesa-vulkan-drivers ;;
esac
want_pkg vulkan-tools
want_cmd vainfo vainfo
if [ -n "$PKGS" ] && ! install_packages "$PKGS" "Vulkan tools"; then
  # Ubuntu 22.04 and older ship vainfo inside libva-utils.
  case " $PKGS " in
    *" vainfo "*) install_packages "${PKGS/vainfo/libva-utils}" "Vulkan tools (libva-utils)" || true ;;
  esac
fi

# The 32-bit half is what Steam's client and DXVK load. The image has it too;
# installing it here keeps host-side Steam tests working.
I386=""
if [ "$CLASS" != "none" ] && ! dpkg -s mesa-vulkan-drivers:i386 >/dev/null 2>&1; then
  I386="mesa-vulkan-drivers:i386 libgl1-mesa-dri:i386"
  install_packages "$I386" "32-bit Mesa" || true
fi

ENCODE="x264"
case "$CLASS" in
  venus|virgl|native)
    if command -v vainfo >/dev/null 2>&1; then
      if vainfo 2>/dev/null | grep -qE 'VAProfileH264.*VAEntrypointEnc'; then
        ENCODE="vaapi"
        say "VA-API H.264 encode: available (the GPU encodes the stream)"
      else
        say "VA-API H.264 encode: not available (Selkies encodes H.264 with x264)"
      fi
    fi
    ;;
  nvidia)
    ENCODE="nvenc"
    say "NVENC encodes the stream"
    ;;
esac

BODY="# Auto-generated by gpu_bootstrap.sh — safe to source
"
BODY="${BODY}export CARD_TYPE=\"$CARD_TYPE\"
export RENDER_MODE=\"$RENDER_MODE\"
export VIDEO_ENCODER=\"$ENCODE\"
"
VIRTIO_ICDS="$(icd_list "$VULKAN_ICD_DIR/virtio_icd.x86_64.json" "$VULKAN_ICD_DIR/virtio_icd.i686.json")"
LVP_ICDS="$(icd_list "$VULKAN_ICD_DIR/lvp_icd.x86_64.json" "$VULKAN_ICD_DIR/lvp_icd.i686.json")"

case "$CLASS" in
  venus|virgl)
    BODY="${BODY}export MESA_LOADER_DRIVER_OVERRIDE=virgl
"
    # Name libva's driver only when that driver is actually installed.
    VA_DRIVER="$(ls /usr/lib/*/dri/*virtio*_drv_video.so 2>/dev/null | head -1)"
    if [ -n "$VA_DRIVER" ]; then
      VA_DRIVER="$(basename "$VA_DRIVER")"
      BODY="${BODY}export LIBVA_DRIVER_NAME=${VA_DRIVER%_drv_video.so}
"
    fi
    ;;
  native)
    :
    ;;
  nvidia)
    :
    ;;
  *)
    BODY="${BODY}export LIBGL_ALWAYS_SOFTWARE=1
export MESA_LOADER_DRIVER_OVERRIDE=llvmpipe
"
    ;;
esac
# Only point Vulkan at ICDs that exist: a wrong path hides every driver.
if { [ "$CLASS" = "venus" ] || [ "$CLASS" = "virgl" ]; } && [ -n "$VIRTIO_ICDS" ]; then
  BODY="${BODY}export VK_ICD_FILENAMES=$VIRTIO_ICDS
"
elif [ "$CLASS" = "none" ] && [ -n "$LVP_ICDS" ]; then
  BODY="${BODY}export VK_ICD_FILENAMES=$LVP_ICDS
"
fi

if [ "$DRY_RUN" = "1" ]; then
  say "would write $RENDER_ENV_FILE:"
  printf '%s\n' "$BODY"
else
  if printf '%s\n' "$BODY" >"$RENDER_ENV_FILE"; then
    say "wrote $RENDER_ENV_FILE (source it for host-side tools)"
  else
    warn "could not write $RENDER_ENV_FILE"
  fi
fi

if [ "$CLASS" = "nvidia" ]; then
  say "an NVIDIA GPU is present: sessions use WORKER_GPU_MODE=nvidia (pinned) and ignore this file"
elif [ "$CLASS" = "none" ]; then
  say "this host will stream in software: WORKER_GPU_MODE=software"
else
  say "this host will stream through Mesa: WORKER_GPU_MODE=drm ($CARD_TYPE)"
  if [ "$CLASS" = "venus" ] || [ "$CLASS" = "virgl" ]; then
    say "Mesa detects VirGL/Venus by itself; only if it does not, add WORKER_MESA_DRIVER=virgl to .env"
  fi
fi
if [ "$ENCODE" = "x264" ]; then
  say "expect H.264 on the CPU: the image's encoder menu picks x264 when no GPU encodes (set WORKER_ENCODER only to lock one codec)"
elif [ "$ENCODE" = "nvenc" ]; then
  say "expect the NVIDIA encoder (SELKIES_ENCODER stays the image default)"
fi
say "run ./doctor.sh for the full check"

launch_session() {
  local response url
  if [ "$DRY_RUN" = "1" ]; then
    say "[dry-run] would start a session: POST $CONTROL_URL/api/session/start (token $TOKEN)"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is missing, so the session cannot be started from here"
    return 1
  fi
  say "starting a session through $CONTROL_URL ..."
  response="$(curl -s --max-time 30 -X POST "$CONTROL_URL/api/session/start" \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d '{"profile":"wifi"}' 2>/dev/null)" || response=""
  url="$(printf '%s' "$response" | sed -n 's/.*"stream_url": *"\([^"]*\)".*/\1/p' | head -1)"
  if [ -n "$url" ]; then
    say "stream ready: $url (login ubuntu; the password is in the API response)"
    return 0
  fi
  warn "no session started. The control plane said:"
  printf '%s\n' "${response:-no answer from $CONTROL_URL}" >&2
  return 1
}

if [ "$LAUNCH_SESSION" = "1" ]; then
  launch_session || exit 1
fi
exit 0
