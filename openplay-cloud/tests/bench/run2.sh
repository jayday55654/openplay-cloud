#!/usr/bin/env bash
# Behaviour tests for the operator scripts, against stub docker/nvidia-smi/curl
# binaries, so they run anywhere (including CI) with no daemon and no GPU.
#
# The scripts under test are copied fresh from the app directory each run, so a
# change to status.sh or doctor.sh is what gets exercised.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# status.sh is the real one under test; doctor.sh is a stub that records
# calls and applies the fix the bench asks for.
cp "$APP/status.sh" "$APP/docker-compose.yml" "$WORK/"
cp "$HERE/doctor-stub.sh" "$WORK/doctor.sh"
mkdir -p "$WORK/state" "$WORK/drm" "$WORK/emptydrm"
: > "$WORK/drm/renderD128"
cp -a "$HERE/stubs/." "$WORK/stubs/"
cp -a "$HERE/stubs2/." "$WORK/stubs2/"
chmod +x "$WORK"/stubs/* "$WORK"/stubs2/*
ok=0; bad=0
expect() { if [ "$2" = "$3" ]; then echo "PASS $1"; ok=$((ok+1)); else echo "FAIL $1 | want [$2] | got [$3]"; bad=$((bad+1)); fi; }
lines() { printf '%s' "$1" | awk 'END{print NR}'; }
prep() { rm -rf $WORK/state; mkdir -p $WORK/state; touch $WORK/state/cp_running $WORK/state/cp_healthy; }
go() { printf '%s\n' "$1" > $WORK/.env; shift
  OUT=$(env PATH="$1:$PATH" STUB_STATE=$WORK/state "${@:2}" $WORK/status.sh 2>$WORK/err); RC=$?; }

SW_ENV='WORKER_GPU_MODE=software
CLOUD_WORKER_IMAGE_EGL=openplay/worker-egl:latest
WORKER_SHM=2g
PUBLIC_HOST_IP=10.0.0.5'

prep; go "$SW_ENV" $WORK/stubs2 DOCTOR_MODE=none
expect "8 software ready"      0 "$RC"
expect "8 one line"            1 "$(lines "$OUT")"
expect "8 says software"       "yes" "$(printf '%s' "$OUT" | grep -q 'software rendering on the CPU' && echo yes || echo no)"
expect "8 not blocked on gpu"  "no"  "$(printf '%s' "$OUT" | grep -qi 'nvidia\|ubuntu-drivers' && echo yes || echo no)"

prep; go "WORKER_GPU_MODE=auto
WORKER_GPUS=1
DRM_DEVICE_DIR=$WORK/drm
CLOUD_WORKER_IMAGE_EGL=openplay/worker-egl:latest
WORKER_SHM=2g
PUBLIC_HOST_IP=10.0.0.5" $WORK/stubs2 DOCTOR_MODE=none
expect "9 drm ready"          0 "$RC"
expect "9 one line"           1 "$(lines "$OUT")"
expect "9 says mesa"          "yes" "$(printf '%s' "$OUT" | grep -q 'Mesa GPU via /dev/dri' && echo yes || echo no)"

prep; go "WORKER_GPU_MODE=drm
DRM_DEVICE_DIR=$WORK/emptydrm
WORKER_SHM=2g
PUBLIC_HOST_IP=10.0.0.5" $WORK/stubs2 DOCTOR_MODE=none
expect "10 forced drm no node" 1 "$RC"
expect "10 run text"           "RUN: ls -l $WORK/emptydrm   # WORKER_GPU_MODE=drm needs a renderD* node" "$OUT"

prep; go "WORKER_GPU_MODE=nvidia
WORKER_SHM=2g
PUBLIC_HOST_IP=10.0.0.5" $WORK/stubs2 DOCTOR_MODE=none
expect "11 forced nvidia no driver" 1 "$RC"
expect "11 run text"               "RUN: sudo ubuntu-drivers autoinstall && sudo reboot" "$OUT"

echo "---"; echo "passed $ok, failed $bad"; [ "$bad" -eq 0 ]
