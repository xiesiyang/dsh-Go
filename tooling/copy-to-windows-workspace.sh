#!/usr/bin/env bash
# Copy the Windows desktop build inputs to a native Windows workspace.
# The destination is D:\mydshgoworld\dsh-Go by default, next to the Flutter SDK.
set -euo pipefail

ROOT=$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DEST=${WINDOWS_WORKSPACE:-/mnt/d/mydshgoworld/dsh-Go}
DRY_RUN=0

usage() {
  cat <<'EOF'
Copy the dsh-Go source tree to a Windows filesystem workspace.

Usage:
  copy-to-windows-workspace.sh [--dry-run] [--dest PATH]

The default destination is /mnt/d/mydshgoworld/dsh-Go (D:\\mydshgoworld\\dsh-Go).
The destination is updated from the WSL checkout; files excluded below are not
copied and existing destination files are not removed.
EOF
}

die() {
  printf 'copy-to-windows-workspace: %s\n' "$*" >&2
  exit 1
}

while (($#)); do
  case $1 in
    --dry-run) DRY_RUN=1; shift ;;
    --dest)
      (($# >= 2)) || die '--dest needs a path'
      DEST=$2
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -d "$ROOT/app" && -f "$ROOT/app/pubspec.yaml" ]] || die "invalid source checkout: $ROOT"
[[ "$DEST" != "$ROOT" ]] || die 'destination must not be the source checkout'

exclude_args=(
  --exclude='.git/'
  --exclude='.refs/'
  --exclude='.claude/'
  --exclude='.harness-tmp*/'
  --exclude='**/.dart_tool/'
  --exclude='app/build/'
  --exclude='app/android/build/'
  --exclude='runtime/.cache/'
  --exclude='runtime/out*/'
  --exclude='runtime/.work/'
  --exclude='runtime/.build-*.log'
  --exclude='tooling/.node-cache/'
  --exclude='tooling/shots/'
  --exclude='tooling/*.log'
  --exclude='**/__pycache__/'
  --exclude='*.pyc'
  --exclude='dist/'
  --exclude='site/build/'
  --exclude='**/node_modules/'
)

rsync_args=(
  --archive
  --copy-links
  --human-readable
  --no-owner
  --no-group
  --omit-dir-times
  "${exclude_args[@]}"
)
if ((DRY_RUN)); then
  rsync_args+=(--dry-run --itemize-changes)
else
  mkdir -p "$DEST"
fi

printf 'Copying source: %s\n' "$ROOT"
printf 'Windows workspace: %s\n' "$DEST"
if ((DRY_RUN)); then
  printf 'Mode: dry-run (no files will be changed)\n'
fi
rsync "${rsync_args[@]}" "$ROOT/" "$DEST/"
if ((DRY_RUN)); then
  printf 'Dry-run complete. Windows path would be: D:\\mydshgoworld\\dsh-Go\n'
else
  printf 'Copy complete. Windows path: D:\\mydshgoworld\\dsh-Go\n'
fi
