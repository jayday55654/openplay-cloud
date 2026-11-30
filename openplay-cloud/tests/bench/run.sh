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
prep() { rm -rf $WORK/state; mkdir -p $WORK/state; }

go() { # $1=env file body ; rest = env assignments ; prints out|rc in globals
  printf '%s\n' "$1" > $WORK/.env
  shift
  OUT=$(env PATH=$WORK/stubs:$PATH STUB_STATE=$WORK/state "$@" $WORK/status.sh 2>$WORK/err)
  RC=$?
}

BASE_ENV='CLOUD_WORKER_IMAGE=openplay/worker:latest
WORKER_SHM=1g
PUBLIC_HOST_IP=127.0.0.1
WORKER_GPU_IDS='

GOOD_ENV='CLOUD_WORKER_IMAGE=openplay/worker:latest
WORKER_SHM=2g
PUBLIC_HOST_IP=10.0.0.5
WORKER_GPU_IDS='

# --- case 1: loopback IP (not a worker setting), doctor fixes -> READY -----
prep; touch $WORK/state/cp_running $WORK/state/cp_healthy
go "$(printf '%s' "$BASE_ENV" | sed 's/^WORKER_SHM=.*/WORKER_SHM=2g/')" DOCTOR_MODE=ip
expect "1 ready exit"      0 "$RC"
expect "1 one line"        1 "$(lines "$OUT")"
expect "1 says ready"      "yes" "$(case "$OUT" in 'STREAM READY — open http://10.0.0.5:32768'*) echo yes;; *) echo no;; esac)"
expect "1 env ip fixed"    "PUBLIC_HOST_IP=192.168.1.20" "$(grep '^PUBLIC_HOST_IP=' $WORK/.env)"
expect "1 log has fix"     "yes" "$(grep -q 'fixed: PUBLIC_HOST_IP' /tmp/openplay-status-fix.log && echo yes || echo no)"
expect "1 stderr is 1 line" 1 "$(lines "$(cat $WORK/err)")"
expect "1 stderr names fix" "yes" "$(grep -q 'applying the safe fixes' $WORK/err && echo yes || echo no)"

# --- case 2: doctor fixes nothing -> exactly one RUN line, one doctor call --
prep; touch $WORK/state/cp_running $WORK/state/cp_healthy
go "$BASE_ENV" DOCTOR_MODE=none
expect "2 run exit"        1 "$RC"
expect "2 one line"        1 "$(lines "$OUT")"
expect "2 run text"        "RUN: ./doctor.sh --fix   # WORKER_SHM=1g is below 2g" "$OUT"
expect "2 doctor once"     "1" "$(cat $WORK/state/doctor.calls)"

# --- case 3: fix changes a worker setting -> ask for a fresh session --------
prep; touch $WORK/state/cp_running $WORK/state/cp_healthy
go "$(printf '%s' "$BASE_ENV" | sed 's/^PUBLIC_HOST_IP=.*/PUBLIC_HOST_IP=10.0.0.5/' | sed 's/^WORKER_SHM=.*/WORKER_SHM=1g/')" DOCTOR_MODE=shm
expect "3 run exit"        1 "$RC"
expect "3 one line"        1 "$(lines "$OUT")"
expect "3 asks restart"    "yes" "$(printf '%s' "$OUT" | grep -q 'the fixed settings apply to a new session' && echo yes || echo no)"

# --- case 4: control plane dead but container exists, comes back -> READY ---
prep; touch $WORK/state/cp_running
go "$GOOD_ENV" DOCTOR_MODE=none STUB_CP_UP=1
expect "4 ready exit"      0 "$RC"
expect "4 one line"        1 "$(lines "$OUT")"
expect "4 says ready"      "yes" "$(case "$OUT" in 'STREAM READY'*) echo yes;; *) echo no;; esac)"
expect "4 force-recreate"  "yes" "$(grep -q -- '--force-recreate' $WORK/state/compose.log && echo yes || echo no)"

# --- case 5: control plane stays dead -> no loop, one RUN line -------------
prep; touch $WORK/state/cp_running
go "$GOOD_ENV" DOCTOR_MODE=none STUB_CP_UP=0
expect "5 exit"            1 "$RC"
expect "5 one line"        1 "$(lines "$OUT")"
expect "5 run text"        "RUN: docker compose up -d --force-recreate control-plane" "$OUT"
expect "5 one compose"     "1" "$(grep -c . $WORK/state/compose.log)"

# --- case 6: no control plane at all -> plain compose up -------------------
prep
go "$GOOD_ENV" DOCTOR_MODE=none STUB_CP_UP=0
expect "6 exit"            1 "$RC"
expect "6 one line"        1 "$(lines "$OUT")"
expect "6 plain up"        "yes" "$(grep -q 'up -d control-plane' $WORK/state/compose.log && echo yes || echo no)"
expect "6 no force"        "no"  "$(grep -q -- '--force-recreate' $WORK/state/compose.log && echo yes || echo no)"

# --- case 7: re-check pass never fixes again (no loop) ---------------------
prep; touch $WORK/state/cp_running $WORK/state/cp_healthy
printf '%s\n' "$BASE_ENV" > $WORK/.env
OUT=$(env PATH=$WORK/stubs:$PATH STUB_STATE=$WORK/state STATUS_FIXED=1 DOCTOR_MODE=both $WORK/status.sh 2>/dev/null); RC=$?
expect "7 exit"            1 "$RC"
expect "7 one line"        1 "$(lines "$OUT")"
expect "7 run text"        "RUN: ./doctor.sh --fix   # WORKER_SHM=1g is below 2g" "$OUT"
expect "7 doctor not run"  "0" "$(cat $WORK/state/doctor.calls 2>/dev/null || echo 0)"

# --- case 8b: ./doctor.sh | sed -n '/Live session/,$p' always says something
# The header is plain and unconditional, so the pipeline cannot silently print
# nothing when Docker is absent, no worker is running, or the header was moved.
DOCT="$WORK/doctor.out"
( command -v timeout >/dev/null 2>&1 && timeout 120 bash "$APP/doctor.sh" || bash "$APP/doctor.sh" ) >"$DOCT" 2>&1 || true
LIVE="$(sed -n '/Live session/,$p' "$DOCT")"
expect "8b live section header found"   "yes" "$(printf '%s' "$LIVE" | grep -q 'Live session' && echo yes || echo no)"
expect "8b live section has more than the header" "yes" "$(printf '%s' "$LIVE" | awk 'END{print (NR > 1) ? "yes" : "no"}')"
expect "8b live section states a status" "yes" \
  "$(printf '%s' "$LIVE" | grep -qE 'worker container|no running worker|not inspected|Docker' && echo yes || echo no)"

# --- case 8c: the two worker images stay apart, and h264 keeps vp9 behind it
expect "8c glx image builds from the glx base" "yes" \
  "$(grep -q 'ARG BASE_IMAGE="ghcr.io/selkies-project/selkies-glx-desktop' "$APP/Dockerfile.worker" && echo yes || echo no)"
expect "8c egl image builds from the egl base" "yes" \
  "$(grep -q 'selkies-egl-desktop:26.04' "$APP/main.py" && echo yes || echo no)"
expect "8c nvidia gets glx, drm and software get egl" "yes" \
  "$(grep -q 'return WORKER_IMAGE if gpu_mode == "nvidia" else WORKER_IMAGE_EGL' "$APP/main.py" && echo yes || echo no)"
expect "8c h264 keeps vp9 as the fallback" "yes" \
  "$(grep -q '"h264": "h264enc,vp9enc' "$APP/main.py" && echo yes || echo no)"

# --- case 8d: installer flags: keep by default, replace only what is named ----
INST="$WORK/inst.sh"
if bash "$APP/make-setup.sh" "$INST" >/dev/null 2>&1; then
  bash "$INST" --dest "$WORK/d1" >"$WORK/d1.log" 2>&1
  expect "8d fresh install" "0" "$?"
  printf '# my own edit\n' >>"$WORK/d1/doctor.sh"
  bash "$INST" --dest "$WORK/d1" >"$WORK/d2.log" 2>&1
  expect "8d second run keeps the edit" "yes" \
    "$(grep -q 'kept   doctor.sh' "$WORK/d2.log" && echo yes || echo no)"
  expect "8d kept run prints the replace command" "yes" \
    "$(grep -q -- '--replace doctor.sh' "$WORK/d2.log" && echo yes || echo no)"
  expect "8d the edit is still there" "yes" \
    "$(grep -q 'my own edit' "$WORK/d1/doctor.sh" && echo yes || echo no)"
  bash "$INST" --dest "$WORK/d1" --replace doctor.sh >"$WORK/d3.log" 2>&1
  expect "8d named file is replaced" "yes" \
    "$(grep -q 'my own edit' "$WORK/d1/doctor.sh" && echo no || echo yes)"
  expect "8d replacement is the shipped copy" "yes" \
    "$(cmp -s "$WORK/d1/doctor.sh" "$APP/doctor.sh" && echo yes || echo no)"
  bash "$INST" --dest "$WORK/d1" --replace nosuchfile.sh >"$WORK/d4.log" 2>&1
  expect "8d unknown name is refused" "1" "$?"
  expect "8d refusal says why" "yes" \
    "$(grep -q 'has no nosuchfile.sh' "$WORK/d4.log" && echo yes || echo no)"
  : >"$WORK/afile"
  bash "$INST" --dest "$WORK/afile" >"$WORK/d5.log" 2>&1
  expect "8d --dest at a file is refused" "1" "$?"
else
  expect "8d installer builds" "yes" "no"
fi

# --- case 8: the worker is picked by label, never by "first name that matches"
# The bug this guards: `docker ps --filter name=openplay- | head -1` returns
# openplay-control-plane, because it sorts before every openplay-<session>. The
# doctor then reported the control plane as the session that had no Steam, no
# GPU node and no desktop.
for script in doctor.sh report.sh; do
  expect "8 $script asks for the worker label" "yes" \
    "$(grep -q 'filter label=openplay.session' "$APP/$script" && echo yes || echo no)"
  # Comments may name the old pattern; only executable lines count.
  expect "8 $script never head-1s the name filter" "0" \
    "$(grep -v '^[[:space:]]*#' "$APP/$script" | grep -c -- '--filter name=openplay-.*head -1' || true)"
  expect "8 $script rejects non-session containers" "yes" \
    "$(grep -q "grep -qE '\^openplay-\[0-9a-f\]{12}\$'" "$APP/$script" && echo yes || echo no)"
done
expect "8 a worker name matches the fallback" "yes" \
  "$(printf 'openplay-0123456789ab\n' | grep -qE '^openplay-[0-9a-f]{12}$' && echo yes || echo no)"
expect "8 the control plane does not" "no" \
  "$(printf 'openplay-control-plane\n' | grep -qE '^openplay-[0-9a-f]{12}$' && echo yes || echo no)"

echo "---"
echo "passed $ok, failed $bad"
[ "$bad" -eq 0 ]
