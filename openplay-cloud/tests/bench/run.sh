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

echo "---"
echo "passed $ok, failed $bad"
[ "$bad" -eq 0 ]
