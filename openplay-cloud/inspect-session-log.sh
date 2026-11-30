#!/usr/bin/env bash
# Summarises a capture-first-session log.
#
# Usage:
#   ./inspect-session-log.sh            # full summary of the newest log here
#   ./inspect-session-log.sh --brief    # ~20 lines, the parts that decide the fix
#   ./inspect-session-log.sh /path/dir  # another folder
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

BRIEF=0
if [ "${1:-}" = "--brief" ] || [ "${1:-}" = "-b" ]; then
  BRIEF=1
  shift
fi

TARGET_DIR="${1:-$HERE}"
if [ ! -d "$TARGET_DIR" ]; then
  echo "Directory not found: $TARGET_DIR" >&2
  exit 1
fi
cd "$TARGET_DIR" || exit 1

shopt -s nullglob
LOGS=(first-session-*.log)
shopt -u nullglob
if [ "${#LOGS[@]}" -eq 0 ]; then
  echo "No first-session-*.log in $TARGET_DIR."
  echo "Run ./capture-first-session.sh first, on the GPU box."
  exit 1
fi

L="$(ls -t "${LOGS[@]}" | head -1)"

diagnose() {
  local found=0
  if grep -qE 'nvidia-smi: +MISSING' "$L"; then
    echo "  Driver missing on the host: install the normal NVIDIA driver first."
    found=1
  fi
  if grep -qE '\[FAIL\] .*(GPU|nvidia)' "$L"; then
    echo "  GPU not visible: check the NVIDIA Container Toolkit and WORKER_GPU_IDS."
    found=1
  fi
  if grep -qE 'fallback screen:|Steam is not installed' "$L"; then
    echo "  Steam failed to launch; the stream path itself works."
    found=1
  fi
  if grep -qE 'no connected RandR output|framebuffer' "$L"; then
    echo "  The X server found no output on the GPU: stop any host X server, set"
    echo "  WORKER_VIDEO_PORT to an empty DP-* (consumer) or DFP (datacenter)."
    found=1
  fi
  if grep -qE 'cdk|cdi|permission denied while trying to connect to the Docker daemon' "$L"; then
    echo "  Permission or device-plugin problem: check the docker group and nvidia-ctk."
    found=1
  fi
  if [ "$found" -eq 0 ]; then
    if grep -q '\[FAIL\]' "$L"; then
      echo "  No known signature; read the FAIL lines above."
    else
      echo "  No FAIL lines: nothing here is blocking the stream."
    fi
  fi
}

if [ "$BRIEF" = "1" ]; then
  echo "=== $L ($(wc -l <"$L") lines) ==="
  printf 'PASS %s  WARN %s  FAIL %s\n' \
    "$(grep -c '\[PASS\]' "$L" || true)" \
    "$(grep -c '\[WARN\]' "$L" || true)" \
    "$(grep -c '\[FAIL\]' "$L" || true)"
  echo
  echo "-- FAIL --"
  FAILS="$(grep -E '\[FAIL\]' "$L" | awk '!seen[$0]++' || true)"
  if [ -n "$FAILS" ]; then printf '%s\n' "$FAILS"; else echo "none"; fi
  echo
  echo "-- image tools --"
  sed -n '/1\. Worker image/,/2\. doctor/p' "$L" | grep -E 'steam|chrome|firefox|fallback page' || echo "(section 1 missing)"
  echo
  echo "-- worker (xrandr / GPU) --"
  ROWS="$(grep -E 'worker container:|GPU visible|(DP|HDMI|DVI|eDP|DFP|VGA)[-0-9.]* (connected|disconnected)' "$L" | awk '!seen[$0]++' | head -6 || true)"
  if [ -n "$ROWS" ]; then printf '%s\n' "$ROWS"; else echo "(no live worker in this capture)"; fi
  echo
  echo "-- launcher (last lines) --"
  sed -n '/--- \/tmp\/openplay-steam\.log/,$p' "$L" | sed -n '2,6p'
  echo
  echo "-- verdict --"
  diagnose
  exit 0
fi

echo "=== Inspecting log: $L ($(wc -l <"$L") lines) ==="
echo
echo "--- Counts ---"
for level in PASS WARN FAIL; do
  printf '%-5s %s\n' "$level" "$(grep -c "\[$level\]" "$L" || true)"
done
echo
echo "--- FAIL lines (fix these first) ---"
FAILS="$(grep -E '\[FAIL\]' "$L" | awk '!seen[$0]++' || true)"
if [ -n "$FAILS" ]; then printf '%s\n' "$FAILS"; else echo "none"; fi
echo
echo "--- WARN lines ---"
WARNS="$(grep -E '\[WARN\]' "$L" | head -n 20 || true)"
if [ -n "$WARNS" ]; then printf '%s\n' "$WARNS"; else echo "none"; fi
echo
echo "--- 1. Worker image ---"
sed -n '/1\. Worker image/,/2\. doctor/p' "$L" || true
echo
echo "--- 2. doctor.sh verdict ---"
grep -E 'doctor\.sh exit code|=== Summary' "$L" || echo "not recorded"
echo
echo "--- Steam & worker logs ---"
sed -n '/--- \/tmp\/openplay-steam\.log/,$p' "$L" | head -n 140 || true
echo
echo "--- Likely cause ---"
diagnose
