#!/usr/bin/env bash
# Invoke the Windows Flutter/MSVC build from WSL without enabling a Linux
# Windows target. The actual build runs in Windows PowerShell.
set -euo pipefail

ROOT=$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/tooling/build-desktop.ps1"

die() {
  printf 'build-windows-from-wsl: %s\n' "$*" >&2
  exit 1
}

command -v powershell.exe >/dev/null 2>&1 || die 'powershell.exe is unavailable; enable WSL Windows interop or run tooling/build-desktop.ps1 in Windows PowerShell.'
command -v wslpath >/dev/null 2>&1 || die 'wslpath is required to convert the WSL checkout path.'
[[ -f "$SCRIPT" ]] || die "missing $SCRIPT"

windows_path() {
  local value=$1
  if [[ $value == /mnt/* || $value == /[a-zA-Z]/* ]]; then
    wslpath -w "$value"
  else
    printf '%s' "$value"
  fi
}

flutter=${FLUTTER_BIN:-${DSH_FLUTTER:-/mnt/d/Tools/flutter-3.47.7/flutter/bin/flutter.bat}}
args=(-NoProfile -ExecutionPolicy Bypass -File "$(windows_path "$SCRIPT")")

while (($#)); do
  case $1 in
    --flutter)
      (($# >= 2)) || die '--flutter needs a path'
      flutter=$2
      shift 2
      ;;
    --out)
      (($# >= 2)) || die '--out needs a directory'
      args+=('-Out' "$(windows_path "$2")")
      shift 2
      ;;
    --entry)
      (($# >= 2)) || die '--entry needs a Dart entry point'
      args+=('-Entry' "$2")
      shift 2
      ;;
    --build-name)
      (($# >= 2)) || die '--build-name needs a version'
      args+=('-BuildName' "$2")
      shift 2
      ;;
    --build-number)
      (($# >= 2)) || die '--build-number needs a number'
      args+=('-BuildNumber' "$2")
      shift 2
      ;;
    --iscc)
      (($# >= 2)) || die '--iscc needs a path'
      args+=('-Iscc' "$(windows_path "$2")")
      shift 2
      ;;
    --dry-run) args+=('-DryRun'); shift ;;
    --no-installer) args+=('-NoInstaller'); shift ;;
    --no-zip) args+=('-NoZip'); shift ;;
    -h|--help)
      sed -n '1,8p' "$0" | sed 's/^# \{0,1\}//'
      printf '\nUsage: %s [--flutter PATH] [--out DIR] [--entry FILE] [--build-name X.Y.Z]\n' "${0##*/}"
      printf '       [--build-number N] [--iscc PATH] [--dry-run] [--no-installer] [--no-zip]\n'
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
done

args+=('-Flutter' "$(windows_path "$flutter")")
printf 'Calling Windows build: powershell.exe'
for arg in "${args[@]:2}"; do printf ' %q' "$arg"; done
printf '\n'
exec powershell.exe "${args[@]}"
