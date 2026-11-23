#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist 2>/dev/null || sed -n 's/.*<string>\([0-9][0-9.]*\)<\/string>.*/\1/p' Info.plist | head -1)"
if [[ -z "$version" ]]; then
  echo "Could not determine application version" >&2
  exit 1
fi
if [[ "${1:-v$version}" != "v$version" ]]; then
  echo "Release version must match Info.plist: v$version" >&2
  exit 1
fi

dotnet run --project windows/CodexRemaining.SelfTests/CodexRemaining.SelfTests.csproj -c Release

output="build/windows/win-x64"
dotnet publish windows/CodexRemaining/CodexRemaining.csproj -c Release -r win-x64 \
  --self-contained true -p:PublishSingleFile=true \
  -p:IncludeNativeLibrariesForSelfExtract=true -p:DebugType=None \
  -o "$output"

test -s "$output/CodexRemaining.exe"
mkdir -p dist
archive="Codex-Remaining-v$version-windows-x64.zip"
rm -f "dist/$archive"
(cd "$output" && zip -X -j "../../../dist/$archive" CodexRemaining.exe)
(cd dist && shasum -a 256 "$archive" > "$archive.sha256")
echo "Created dist/$archive"
