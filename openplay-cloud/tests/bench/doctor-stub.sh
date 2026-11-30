#!/usr/bin/env bash
S="${STUB_STATE:?}"
ENVF="$1"; [ "$ENVF" = "--fix" ] && ENVF=""
[ -z "$ENVF" ] && ENVF=$WORK/.env
echo "$(( $(cat "$S/doctor.calls" 2>/dev/null || echo 0) + 1 ))" > "$S/doctor.calls"
case "${DOCTOR_MODE:-none}" in
  both)
    sed -i 's/^WORKER_SHM=.*/WORKER_SHM=2g/' "$ENVF"
    sed -i 's/^PUBLIC_HOST_IP=.*/PUBLIC_HOST_IP=192.168.1.20/' "$ENVF"
    echo "       fixed: WORKER_SHM=2g (was 1g)"
    echo "       fixed: PUBLIC_HOST_IP=192.168.1.20 (was 127.0.0.1)" ;;
  ip)
    sed -i 's/^PUBLIC_HOST_IP=.*/PUBLIC_HOST_IP=192.168.1.20/' "$ENVF"
    echo "       fixed: PUBLIC_HOST_IP=192.168.1.20 (was 127.0.0.1)" ;;
  shm)
    sed -i 's/^WORKER_SHM=.*/WORKER_SHM=2g/' "$ENVF"
    echo "       fixed: WORKER_SHM=2g (was 1g)" ;;
esac
exit 0
