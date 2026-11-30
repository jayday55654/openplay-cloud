#!/usr/bin/env bash
# Rejects corrupted shell scripts before they run.
#
# A pasted copy can arrive cut short, or with its logical OR turned into literal
# text. The second kind still parses — bash reads it as a stray argument — so it
# runs and quietly does the wrong thing. Both are caught here.
#
# A file can also parse perfectly and still be the wrong file: a draft that
# writes its own gpu_bootstrap.sh replaces the real one with an older, weaker
# copy that passes every syntax check. The markers below are what those copies
# lose, so a replaced script is reported instead of used.
#
# Every operational script also runs the corruption test on itself before doing
# any work, so a corrupted copy refuses to start instead of executing halfway.
#
#   ./check-scripts.sh            # every shell script in this folder
#   ./check-scripts.sh foo.sh     # just these
#
# Exit code: 0 all usable, 1 at least one is corrupt.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE" || exit 1

# The bracket keeps this pattern from matching the line that defines it.
CORRUPT_RE='\\[v]ert|&am[p];|&#12[4]|&g[t];|&l[t];|&quo[t];|&#3[9];'

# What a genuine file has and a replaced one does not.
shape_check() {
  local file="$1" base="${1##*/}" bad=0
  case "$base" in
    gpu_bootstrap.sh)
      if ! grep -q -- '--launch' "$file" 2>/dev/null; then
        printf '[FAIL] %s: older copy (cannot start a session)\n' "$file"
        bad=1
      fi
      ;;
    openplay_master.sh)
      if grep -q 'write_gpu_bootstrap' "$file" 2>/dev/null; then
        printf '[FAIL] %s: regenerates the scripts instead of running them\n' "$file"
        bad=1
      fi
      ;;
  esac
  case "$base" in
    gpu_bootstrap.sh|openplay_master.sh|doctor.sh|status.sh|report.sh|capture-first-session.sh|inspect-session-log.sh)
      if ! grep -q '_OPENPLAY_SELF' "$file" 2>/dev/null; then
        printf '[FAIL] %s: older copy (no self-check before it runs)\n' "$file"
        bad=1
      fi
      ;;
  esac
  return "$bad"
}

check_one() {
  local file="$1" bad=0 err rc
  err="$(bash -n "$file" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '[FAIL] %s: syntax error\n' "$file"
    printf '%s\n' "$err" | sed -n '1,3p' | sed 's/^/         /'
    bad=1
  elif [ -n "$err" ]; then
    # A file cut inside a here-document only warns; the rest is swallowed.
    printf '[FAIL] %s: ends unexpectedly (the parser warned)\n' "$file"
    printf '%s\n' "$err" | sed -n '1,2p' | sed 's/^/         /'
    bad=1
  fi
  if grep -qE "$CORRUPT_RE" "$file" 2>/dev/null; then
    printf '[FAIL] %s: mangled operators (a pasted copy)\n' "$file"
    bad=1
  fi
  if ! shape_check "$file"; then
    bad=1
  fi
  if [ "$bad" -eq 0 ]; then
    printf '[PASS] %s\n' "$file"
  fi
  return "$bad"
}

FILES=()
if [ "$#" -gt 0 ]; then
  FILES=("$@")
else
  while IFS= read -r candidate; do
    FILES+=("$candidate")
  done < <(
    find . -type f \( -name '*.sh' -o -name 'openplay-steam' \) \
      -not -path './.venv/*' -not -path './.git/*' \
      | sed 's|^\./||' | sort
  )
fi

# The worker image builds on a Selkies base that ends as the desktop user
# (uid 1000). Package installs and chmod only work as root, and the entrypoint
# needs the base's user back, so the Dockerfile must switch twice. Without this
# the first build fails on the box and nothing here would have noticed.
check_worker_image() {
  local file="$1" bad=0 first_root first_run last_user last_name
  [ -f "$file" ] || return 0
  first_root=$(grep -n '^USER root$' "$file" | head -1 | cut -d: -f1)
  first_run=$(grep -n '^RUN ' "$file" | head -1 | cut -d: -f1)
  if [ -z "$first_root" ] || [ -z "$first_run" ] || [ "$first_root" -gt "$first_run" ]; then
    printf '[FAIL] %s: RUN steps would run as the base image user (uid 1000), not root\n' "$file"
    bad=1
  fi
  last_user=$(grep -n '^USER ' "$file" | tail -1 | cut -d: -f1)
  last_name=$(sed -n "${last_user}p" "$file" 2>/dev/null | awk '{print $2}')
  if [ -z "$last_user" ] || [ "$last_name" = "root" ]; then
    printf '[FAIL] %s: does not hand the image back to the desktop user\n' "$file"
    bad=1
  fi
  return "$bad"
}

FAILED=0
for file in "${FILES[@]}"; do
  if [ ! -f "$file" ]; then
    printf '[FAIL] %s: not found\n' "$file"
    FAILED=$((FAILED + 1))
    continue
  fi
  check_one "$file" || FAILED=$((FAILED + 1))
done

if [ "$#" -eq 0 ] && [ -f Dockerfile.worker ]; then
  if check_worker_image Dockerfile.worker; then
    printf '[PASS] Dockerfile.worker\n'
  else
    FAILED=$((FAILED + 1))
  fi
fi

printf '\n%d file(s) checked, %d corrupt\n' "${#FILES[@]}" "$FAILED"
if [ "$FAILED" -gt 0 ]; then
  printf 'A corrupt file must not run: copy it again from the repo.\n'
  exit 1
fi
printf 'All scripts are usable.\n'
