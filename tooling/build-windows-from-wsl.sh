#!/usr/bin/env bash
# Invoke the Windows Flutter/MSVC build from WSL without enabling a Linux
# Windows target. The actual build runs in Windows PowerShell.
set -euo pipefail

ROOT=$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

die() {
  printf 'build-windows-from-wsl: %s\n' "$*" >&2
  exit 1
}

windows_path() {
  local value=$1
  if [[ $value == /* || $value == ./* || $value == ../* ]]; then
    wslpath -aw "$value"
  else
    printf '%s' "$value"
  fi
}

native_dir() {
  local win
  if [[ $1 == [a-zA-Z]:* ]]; then wslpath -u "$1"; return; fi
  win=$(wslpath -aw "$1")
  [[ $win == [a-zA-Z]:* ]] || die "use a local Windows drive for $1"
  wslpath -u "$win"
}

flutter=${FLUTTER_BIN:-${DSH_FLUTTER:-flutter.bat}}
work_root='' out='' iscc='' entry=''
dry_run=0 installer=1 zip=1
args=()

while (($#)); do
  case $1 in
    --flutter)
      (($# >= 2)) || die '--flutter needs a path'
      flutter=$2
      shift 2
      ;;
    --out)
      (($# >= 2)) || die '--out needs a directory'
      out=$2
      shift 2
      ;;
    --work-root)
      (($# >= 2)) || die '--work-root needs a directory'
      work_root=$2
      shift 2
      ;;
    --entry)
      (($# >= 2)) || die '--entry needs a Dart entry point'
      entry=$2
      args+=('-Entry' "$entry")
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
      iscc=$2
      shift 2
      ;;
    --offline-pub) args+=('-OfflinePub'); shift ;;
    --dry-run) dry_run=1; args+=('-DryRun'); shift ;;
    --no-installer) installer=0; args+=('-NoInstaller'); shift ;;
    --no-zip) zip=0; args+=('-NoZip'); shift ;;
    -h|--help)
      printf 'Usage: %s [--work-root DIR] [--out DIR] [--flutter PATH] [--iscc PATH]\n' "${0##*/}"
      printf '       [--entry FILE] [--build-name X.Y.Z] [--build-number N] [--offline-pub]\n'
      printf '       [--dry-run] [--no-installer] [--no-zip]\nSee docs/ops/windows-local-build.md\n'
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -z $entry ]] || installer=0
((installer || zip)) || die 'no output selected: --no-zip requires an installer build'
for tool in wslpath git tar sha256sum; do
  command -v "$tool" >/dev/null || die "missing $tool; check Windows interop and PATH"
done
if ((installer)); then
  command -v python3 >/dev/null || die 'python3 is required for installer artwork'
fi
system32=/mnt/c/Windows/System32
powershell=$(command -v powershell.exe || printf '%s' "$system32/WindowsPowerShell/v1.0/powershell.exe")
win_tar=$(command -v tar.exe || printf '%s' "$system32/tar.exe")
[[ -x $powershell && -x $win_tar ]] || die 'missing powershell.exe or tar.exe; check Windows interop and PATH'
ps=("$powershell" -NoProfile -NonInteractive -ExecutionPolicy Bypass)
profile=$("${ps[@]}" -Command '[Console]::OutputEncoding = [Text.Encoding]::UTF8; $env:USERPROFILE')
home_win=$(wslpath -u "${profile%$'\r'}")
work_root=$(native_dir "${work_root:-$home_win/dsh-build}")
id=$(date +%Y%m%d-%H%M%S)-$$
work="$work_root/$id"
out=$(native_dir "${out:-$home_win/Downloads/DSH-Go-$id}")
printf 'Workspace: %s\nOutput: %s\n' "$work" "$out"
args+=('-Flutter' "$(windows_path "$flutter")" '-WslBuild')
if [[ -n $iscc ]]; then args+=('-Iscc' "$(windows_path "$iscc")"); fi
if ((dry_run)); then
  exec "${ps[@]}" -File "$(windows_path "$ROOT/tooling/build-desktop.ps1")" "${args[@]}"
fi

mkdir -p "$work_root/cache/pub"
mkdir "$work" "$work/src" "$work/temp"
cat > "$work/Directory.Build.props" <<'EOF'
<Project>
  <PropertyGroup Condition="Exists('$(MSBuildProgramFiles32)\Windows Kits\10\Lib')">
    <UCRTContentRoot>$(MSBuildProgramFiles32)\Windows Kits\10\</UCRTContentRoot>
  </PropertyGroup>
  <PropertyGroup Condition="Exists('$(MSBuildThisFileDirectory)..\cache\atl\include\atlstr.h')">
    <VC_ATLMFC_IncludePath>$(MSBuildThisFileDirectory)..\cache\atl\include;</VC_ATLMFC_IncludePath>
    <VC_LibraryPath_ATL_x64>$(MSBuildThisFileDirectory)..\cache\atl\lib\x64;</VC_LibraryPath_ATL_x64>
  </PropertyGroup>
</Project>
EOF
cd "$ROOT"
git ls-files -z -- ':!CLAUDE.md' |
  while IFS= read -r -d '' path; do
    if [[ -f $path && ! -L $path ]]; then printf '%s\0' "$path"; fi
  done | tar -cf - --null -T - | "$win_tar" -xf - -C "$(windows_path "$work/src")"
if ((installer)); then
  python3 -B "$work/src/tooling/desktop/make-installer-art.py" --out "$work/art"
fi
cd "$work/src"
"${ps[@]}" -File "$(windows_path "$PWD/tooling/build-desktop.ps1")" "${args[@]}"
cd dist
shopt -s nullglob
archives=(dsh-go-windows-x64-*.zip)
setups=(dsh-go-windows-x64-*-setup.exe)
(( ${#archives[@]} == zip && ${#setups[@]} == installer )) || die "unexpected output in $PWD"
mkdir -p "$out"
for file in "${archives[@]}" "${setups[@]}"; do
  [[ ! -e $out/$file && ! -e $out/$file.sha256 ]] || die "output already exists: $out/$file"
done
for file in "${archives[@]}" "${setups[@]}"; do
  cp "$file" "$out/"
  (cd "$out" && sha256sum "$file" > "$file.sha256")
done
printf 'Built: %s\n' "$(windows_path "$out")"
