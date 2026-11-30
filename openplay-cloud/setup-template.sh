#!/usr/bin/env bash
# OpenPlay Cloud: one file that puts the project on a box.
#
# It adds the files that are missing and never replaces a file already there.
# Everything travels inside this script — xz-compressed, with a checksum per
# file — so a copy that arrived cut short stops before writing anything.
#
#   ./openplay_setup.sh                  # fill in what is missing
#   ./openplay_setup.sh --check          # say what it would do, write nothing
#   ./openplay_setup.sh --replace NAME.. # put the shipped NAME(s) back
#   ./openplay_setup.sh --run            # ... then ./openplay_master.sh
#   ./openplay_setup.sh --launch         # ... then ./openplay_master.sh --launch
#   ./openplay_setup.sh --dest DIR       # install somewhere else
#
# A file that exists but differs is kept and listed; --replace is the only way
# to overwrite one. .env is never written — only .env.example travels.
set -u

# --- refuse to run a corrupted copy ------------------------------------------
# A pasted copy can arrive cut short, or with its logical OR turned into literal
# text; that second shape still parses, so it would run and quietly misbehave.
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

MODE="install"
DEST="${SETUP_DEST:-}"
RUN_AFTER=0
REPLACE_LIST=""
MASTER_ARGS=""

usage() {
  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

die() {
  printf '%s: %s\n' "${0##*/}" "$*" >&2
  exit 1
}

warn() {
  printf '%s: %s\n' "${0##*/}" "$*" >&2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --replace)
      shift
      # One or more names, up to the next option: an upgrade usually has several.
      while [ "$#" -gt 0 ] && [ "${1#-}" = "$1" ]; do
        REPLACE_LIST="$REPLACE_LIST ${1#./}"
        shift
      done
      [ -n "$REPLACE_LIST" ] || die "--replace needs a file name"
      ;;
    --run) RUN_AFTER=1; shift ;;
    --launch) RUN_AFTER=1; MASTER_ARGS="--launch"; shift ;;
    --dest)
      [ "$#" -ge 2 ] || die "--dest needs a directory"
      DEST="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

wanted() {
  case " $REPLACE_LIST " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1
  fi
}

# A file that parses but is not the one shipped: an older copy, or one written
# by an all-in-one draft. Only used to explain why it was kept.
looks_old() {
  local file="$1"
  case "${file##*/}" in
    gpu_bootstrap.sh)
      grep -q -- '--launch' "$file" 2>/dev/null || return 0
      ;;
    openplay_master.sh|doctor.sh|status.sh|report.sh|capture-first-session.sh|inspect-session-log.sh|check-scripts.sh)
      grep -q '_OPENPLAY_SELF' "$file" 2>/dev/null || return 0
      ;;
  esac
  return 1
}

read -r -d '' PAYLOAD_B64 <<'OPENPLAY_PAYLOAD' || true
@@PAYLOAD@@
OPENPLAY_PAYLOAD

[ -n "$PAYLOAD_B64" ] || die "this copy carries no payload; it was generated incompletely"
command -v base64 >/dev/null 2>&1 || die "base64 is missing, so the payload cannot be unpacked"
command -v tar >/dev/null 2>&1 || die "tar is missing, so the payload cannot be unpacked"
command -v xz >/dev/null 2>&1 || die "xz is missing: sudo apt-get install -y xz-utils, or copy the folder instead"

TMP="$(mktemp -d)" || die "could not create a temporary directory"
trap 'rm -rf "$TMP"' EXIT INT TERM

printf '%s' "$PAYLOAD_B64" | base64 -d >"$TMP/payload.tgz" 2>/dev/null ||
  die "the payload could not be decoded; copy this file again"
tar -xJf "$TMP/payload.tgz" -C "$TMP" 2>/dev/null ||
  die "the payload could not be unpacked (it needs xz: sudo apt-get install -y xz-utils); copy this file again"
[ -f "$TMP/MANIFEST" ] || die "the payload has no manifest; copy this file again"
[ -d "$TMP/files" ] || die "the payload has no files; copy this file again"

# A name under --replace that this installer does not ship would otherwise be
# ignored in silence, and the old copy would stay behind after "replacing" it.
if [ -n "$REPLACE_LIST" ]; then
  for want in $REPLACE_LIST; do
    cut -f2 "$TMP/MANIFEST" | grep -qxF "$want" ||
      die "--replace: this installer has no $want (run --check to see the file names)"
  done
fi

if [ -z "$DEST" ]; then
  if [ -f ./main.py ] || [ -f ./openplay_master.sh ]; then
    DEST="$PWD"
  else
    DEST="$PWD/openplay-cloud"
  fi
fi
DEST="${DEST%/}"
if [ -n "$DEST" ] && [ -e "$DEST" ] && [ ! -d "$DEST" ]; then
  die "--dest $DEST is a file, not a directory"
fi

printf 'openplay: %s into %s\n' "$([ "$MODE" = "check" ] && echo 'checking' || echo 'installing')" "$DEST"

installed=0
unchanged=0
kept=0
replaced=0
INSTALLED_LIST=""
REPLACED_LIST=""
KEPT_LIST=""
OLD_LIST=""

while IFS='	' read -r want_hash rel; do
  [ -n "${rel:-}" ] || continue
  src="$TMP/files/$rel"
  target="$DEST/$rel"
  [ -f "$src" ] || { warn "the payload has no $rel; skipping"; continue; }
  got_hash="$(hash_file "$src")"
  if [ -n "$got_hash" ] && [ "$got_hash" != "$want_hash" ]; then
    die "the payload is damaged at $rel; copy this file again"
  fi

  if [ -f "$target" ]; then
    if [ "$(hash_file "$target")" = "$want_hash" ]; then
      unchanged=$((unchanged + 1))
      continue
    fi
    if wanted "$rel"; then
      REPLACED_LIST="$REPLACED_LIST $rel"
      if [ "$MODE" = "check" ]; then
        printf '  would replace %s\n' "$rel"
        replaced=$((replaced + 1))
        continue
      fi
      mkdir -p "$(dirname "$target")" && cp "$src" "$target" ||
        die "could not replace $rel"
      replaced=$((replaced + 1))
      continue
    fi
    kept=$((kept + 1))
    KEPT_LIST="$KEPT_LIST $rel"
    if looks_old "$target"; then
      OLD_LIST="$OLD_LIST $rel"
    fi
    continue
  fi

  if [ "$MODE" = "check" ]; then
    printf '  would add %s\n' "$rel"
    installed=$((installed + 1))
    continue
  fi
  mkdir -p "$(dirname "$target")" && cp "$src" "$target" || die "could not write $rel"
  case "$rel" in
    *.sh) chmod 755 "$target" ;;
    worker/openplay-steam) chmod 755 "$target" ;;
  esac
  installed=$((installed + 1))
  INSTALLED_LIST="$INSTALLED_LIST $rel"
done <"$TMP/MANIFEST"

printf '\n'
if [ "$MODE" = "check" ]; then
  printf 'would add %d, would replace %d, kept %d. Nothing was written.\n' "$installed" "$replaced" "$kept"
  exit 0
fi

printf 'added %d, replaced %d, unchanged %d, kept your own %d\n' "$installed" "$replaced" "$unchanged" "$kept"
if [ "$replaced" -gt 0 ]; then
  for rel in $REPLACED_LIST; do
    printf '  replaced %s (now the shipped copy)\n' "$rel"
  done
fi
if [ "$kept" -gt 0 ]; then
  for rel in $KEPT_LIST; do
    printf '  kept   %s (differs from the shipped copy)\n' "$rel"
  done
  if [ -z "$REPLACE_LIST" ]; then
    printf 'Take the shipped copies of all of them with:\n  %s --dest %s --replace%s\n' \
      "${0##*/}" "$DEST" "$KEPT_LIST"
  fi
fi
if [ -n "$OLD_LIST" ]; then
  printf '\nThese look like older copies, and are the ones that cause odd failures:\n'
  for rel in $OLD_LIST; do
    printf '  %s\n' "$rel"
  done
  printf 'Put the shipped one back with: ./%s --replace %s\n' "${0##*/}" "$(printf '%s' "$OLD_LIST" | awk '{print $1}')"
fi

if [ ! -f "$DEST/.env" ] && [ -f "$DEST/.env.example" ]; then
  printf '\nThere is no .env yet: cp %s/.env.example %s/.env\n' "$DEST" "$DEST"
fi
if [ -x "$DEST/check-scripts.sh" ]; then
  printf '\n'
  ( cd "$DEST" && ./check-scripts.sh ) || printf 'check-scripts found a problem above.\n' >&2
fi

if [ "$installed" -eq 0 ] && [ "$replaced" -eq 0 ] && [ "$unchanged" -gt 0 ]; then
  printf '\nNothing to add: this folder already has every file.\n'
fi

if [ "$RUN_AFTER" = "1" ]; then
  if [ -x "$DEST/openplay_master.sh" ]; then
    printf '\nrunning %s/openplay_master.sh %s\n' "$DEST" "$MASTER_ARGS"
    cd "$DEST" || die "could not enter $DEST"
    # shellcheck disable=SC2086
    exec ./openplay_master.sh $MASTER_ARGS
  fi
  warn "openplay_master.sh is not executable in $DEST, so nothing was run"
fi

printf '\nnext: cd %s && ./openplay_master.sh --launch\n' "$DEST"
