#!/usr/bin/env bash
# Regenerates the single-file installer (openplay_setup.sh).
#
#   ./make-setup.sh                # code plus RUNBOOK.md, xz-compressed
#   ./make-setup.sh --with-docs    # also README.md and FIRST_RUN.md
#   ./make-setup.sh out.sh         # write somewhere else
#
# The installer is generated, never hand-edited: it carries a compressed copy of
# every shipped file plus its checksum, so it goes stale the moment one of them
# changes. Run this again after editing anything.
#
# The payload is xz rather than gzip because the scripts are mostly repeated
# shell text: the same 24 files take 62 KiB with gzip and 54 KiB with xz, which
# matters when the file has to travel to the box. README and FIRST_RUN stay out
# by default — they are for reading on GitHub, and RUNBOOK is the one the box
# needs.
set -eu
cd "$(dirname "$0")"

WITH_DOCS=0
OUT=""
for arg in "$@"; do
  case "$arg" in
    --with-docs) WITH_DOCS=1 ;;
    -h|--help)
      awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *) OUT="$arg" ;;
  esac
done
OUT="${OUT:-../files/openplay_setup.sh}"

TEMPLATE="setup-template.sh"
[ -f "$TEMPLATE" ] || { printf 'make-setup: %s is missing\n' "$TEMPLATE" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"

python3 - "$TEMPLATE" "$OUT" "$WITH_DOCS" <<'PY'
import base64
import hashlib
import io
import os
import sys
import tarfile

template_path, out_path, with_docs = sys.argv[1], sys.argv[2], sys.argv[3] == "1"

SUFFIXES = (".sh", ".py", ".md", ".html", ".yml", ".txt", ".json", ".desktop")
EXACT = {
    "Dockerfile",
    "Dockerfile.worker",
    ".dockerignore",
    ".env.example",
    "openplay-steam",
    "session-error.html",
    ".gitignore",
    "Caddyfile",
}
# Without these the box cannot build or start the control plane, so an
# incomplete payload is refused rather than shipped.
REQUIRED = {
    "Dockerfile",
    "Dockerfile.worker",
    "docker-compose.yml",
    "main.py",
    "index.html",
    "requirements.txt",
    ".env.example",
}
SKIP_DIRS = {".venv", "__pycache__", ".git"}
SKIP_NAMES = {"make-setup.sh", "setup-template.sh", "openplay_setup.sh"}
SKIP_PREFIX = ("first-session-", "report-")
GITHUB_ONLY = {"README.md", "FIRST_RUN.md"}

entries = []
for root, dirs, names in os.walk("."):
    dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
    for name in sorted(names):
        rel = os.path.normpath(os.path.join(root, name))
        if rel.startswith("./"):
            rel = rel[2:]
        if os.sep in rel and rel.split(os.sep)[0] in SKIP_DIRS:
            continue
        if name in SKIP_NAMES or name.endswith(("~", ".swp", ".log", ".pyc", ".tgz")):
            continue
        if name.startswith(SKIP_PREFIX):
            continue
        if not with_docs and name in GITHUB_ONLY:
            continue
        if name in EXACT or name.endswith(SUFFIXES):
            entries.append(rel)

if not entries:
    sys.exit("make-setup: nothing to package")

missing = sorted(REQUIRED - set(entries))
if missing:
    sys.exit("make-setup: refusing to build an incomplete installer, missing: " + ", ".join(missing))

manifest = []
raw = io.BytesIO()
with tarfile.open(fileobj=raw, mode="w:xz", preset=9) as tar:
    for rel in sorted(entries):
        with open(rel, "rb") as handle:
            data = handle.read()
        manifest.append("%s\t%s" % (hashlib.sha256(data).hexdigest(), rel))
        info = tarfile.TarInfo("files/" + rel)
        info.size = len(data)
        info.mode = 0o755 if (rel.endswith(".sh") or rel == "worker/openplay-steam") else 0o644
        info.mtime = 0
        tar.addfile(info, io.BytesIO(data))
    blob = ("\n".join(manifest) + "\n").encode()
    info = tarfile.TarInfo("MANIFEST")
    info.size = len(blob)
    info.mode = 0o644
    info.mtime = 0
    tar.addfile(info, io.BytesIO(blob))

payload = base64.b64encode(raw.getvalue()).decode()
wrapped = "\n".join(payload[i:i + 76] for i in range(0, len(payload), 76))

with open(template_path) as handle:
    template = handle.read()
if "@@PAYLOAD@@" not in template:
    sys.exit("make-setup: the template has no @@PAYLOAD@@ marker")
text = template.replace("@@PAYLOAD@@", wrapped)

with open(out_path, "w") as handle:
    handle.write(text)
os.chmod(out_path, 0o755)

print("make-setup: %d files, %d KiB compressed, %d KiB as text -> %s"
      % (len(entries), len(raw.getvalue()) // 1024, len(text) // 1024, out_path))
PY
